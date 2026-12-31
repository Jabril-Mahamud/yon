package internal

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// fakeKube answers the kubectl calls the server makes. Created Jobs join the
// list, so a GET after a POST sees them like the real cluster would.
type fakeKube struct {
	t        *testing.T
	disabled bool
	jobs     []map[string]any
	created  [][]byte
	logs     []string // args of each logs call
}

func (f *fakeKube) kubectl(stdin []byte, args ...string) ([]byte, error) {
	cmd := strings.Join(args, " ")
	switch {
	case cmd == "get namespace yon-system -o json":
		ann := map[string]string{"yon.dev/deploys": "enabled"}
		if f.disabled {
			ann = nil
		}
		return json.Marshal(map[string]any{"metadata": map[string]any{"annotations": ann}})
	case cmd == "-n argocd get applications -o json":
		return mustRead(f.t, "testdata/apps.json"), nil
	case cmd == "get ingress -A -o json":
		return mustRead(f.t, "testdata/ingresses.json"), nil
	case cmd == "get pods -A -l app.kubernetes.io/managed-by=yon -o json":
		return mustRead(f.t, "testdata/pods.json"), nil
	case cmd == "get namespaces -o json":
		// The status fixtures plus a project on a platform of its own (notes).
		return bytes.Replace(mustRead(f.t, "testdata/namespaces.json"), []byte("\n  ]"),
			[]byte(`,{"metadata":{"name":"notes","labels":{"yon.dev/project":"notes","yon.dev/platform":"notes"}}}]`), 1), nil
	case cmd == "get deployments,cronjobs -A -l yon.dev/group -o json":
		return []byte(`{"items":[]}`), nil
	case cmd == "get cronjobs -A -o json":
		return []byte(cronJobs), nil
	case cmd == "get resourcequotas -A -o json":
		return []byte(`{"items":[{"metadata":{"namespace":"media"},"status":{"hard":{"pods":"20"},"used":{"pods":"19"}}}]}`), nil
	case cmd == "-n yon-system get jobs -l yon.dev/deploy -o json":
		return json.Marshal(map[string]any{"items": f.jobs})
	case strings.HasPrefix(cmd, "-n yon-system logs "):
		f.logs = append(f.logs, cmd)
		return []byte("step 1/3 build\n"), nil
	case cmd == "create -f - -o json":
		f.created = append(f.created, stdin)
		var obj map[string]any
		if err := json.Unmarshal(stdin, &obj); err != nil {
			f.t.Fatalf("created object isn't JSON: %v", err)
		}
		obj["metadata"].(map[string]any)["uid"] = "uid-1"
		if obj["kind"] == "Job" {
			f.jobs = append(f.jobs, obj)
		}
		return json.Marshal(obj)
	}
	f.t.Fatalf("unexpected kubectl %s", cmd)
	return nil, nil
}

func newTestServer(t *testing.T, f *fakeKube) *httptest.Server {
	f.t = t
	s := &Server{Kubectl: f.kubectl, Image: "localhost:5001/yon:e2e", YonRepo: "https://github.com/o/yon.git", Now: time.Now}
	ts := httptest.NewServer(s.Handler())
	t.Cleanup(ts.Close)
	return ts
}

func call(t *testing.T, ts *httptest.Server, method, path, groups, body string) (int, string) {
	t.Helper()
	req, _ := http.NewRequest(method, ts.URL+path, strings.NewReader(body))
	if body != "" {
		req.Header.Set("Content-Type", "application/json") // what the UI's api() sends
	}
	if groups != "-" {
		req.Header.Set("X-Forwarded-User", "sam")
		req.Header.Set("X-Forwarded-Groups", groups)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var b bytes.Buffer
	b.ReadFrom(resp.Body)
	return resp.StatusCode, b.String()
}

const demoDeploy = `{"repo":"https://github.com/Jabril-Mahamud/yon-demo","name":"demo"}`

// Problem: any realm user could deploy code: every Keycloak login reaches the UI.
// Fix: writes need yon-admins in X-Forwarded-Groups (403 otherwise); no
// X-Forwarded-User at all is 401. Reads are for every logged-in user, scoped to their projects.
// Context: oauth2-proxy sets the headers and the API listens on 127.0.0.1 only, so
// nothing reaches it with forged ones.
func TestWritesNeedAdminGroup(t *testing.T) {
	ts := newTestServer(t, &fakeKube{})
	for _, c := range []struct {
		method, groups string
		want           int
	}{
		{"POST", "yon-users", http.StatusForbidden},
		{"POST", "yon-users,yon-admins", http.StatusAccepted},
		{"POST", "-", http.StatusUnauthorized},
		{"GET", "-", http.StatusUnauthorized},
		{"GET", "yon-users", http.StatusOK},
	} {
		path := "/api/deploys"
		if got, body := call(t, ts, c.method, path, c.groups, demoDeploy); got != c.want {
			t.Errorf("%s %s as %q = %d (%s), want %d", c.method, path, c.groups, got, body, c.want)
		}
	}
}

// Problem: form fields reaching argv: name="x --dir /etc" or a file:// repo turns the
// deploy form into command injection.
// Fix: JobArgv validates every field (ValidName, GitHub-only repo, ValidSecretKey,
// KEY=VALUE build args) and builds argv itself; bad input is a 400 before any
// Job exists. Good input gives exactly the `yon add` the CLI would run.
// Context: trust boundary: the only place user input becomes a process. The Job passes
// argv as sh positional args, never inside the -c string.
func TestJobArgvFromValidatedFields(t *testing.T) {
	bad := []DeployRequest{
		{Repo: "https://github.com/o/r", Name: "x --dir /etc"},
		{Repo: "file:///etc"},
		{Repo: "https://gitlab.com/a/b"},
		{Repo: "https://github.com/o/r/../../x"},
		{Repo: "--upload-pack=touch /tmp/x"},
		{Repo: "https://github.com/o/r", Secrets: map[string]string{"a-b": "v"}},
		{Repo: "https://github.com/o/r", BuildArgs: []string{"X=1\nY=2"}},
		{Repo: "https://github.com/o/r", BuildArgs: []string{"--dir=/etc"}},
	}
	for _, r := range bad {
		if argv, err := JobArgv(r); err == nil {
			t.Errorf("JobArgv(%+v) = %q, want error", r, argv)
		}
	}
	ts := newTestServer(t, &fakeKube{})
	if got, _ := call(t, ts, "POST", "/api/deploys", "yon-admins", `{"repo":"file:///etc"}`); got != http.StatusBadRequest {
		t.Errorf("bad repo via API = %d, want 400", got)
	}

	got, err := JobArgv(DeployRequest{
		Repo: "https://github.com/o/r", Postgres: true,
		Secrets:   map[string]string{"API_KEY": "v", "DB_URL": "w"},
		BuildArgs: []string{"frontend:X=1"},
	})
	want := []string{"yon", "add", "https://github.com/o/r", "--name", "r", "--postgres",
		"--secret", "API_KEY", "--secret", "DB_URL", "--build-arg", "frontend:X=1"}
	if err != nil || !slices.Equal(got, want) {
		t.Errorf("JobArgv = %q, %v; want %q", got, err, want)
	}
	got, err = JobArgv(DeployRequest{Repo: "git@github.com:o/my-app.git", Name: "web"})
	if want := []string{"yon", "add", "git@github.com:o/my-app.git", "--name", "web"}; err != nil || !slices.Equal(got, want) {
		t.Errorf("JobArgv ssh = %q, %v; want %q", got, err, want)
	}
}

// Problem: secret values echoed in API JSON or the Job spec: Job specs and logs are
// readable by anyone who can read the API.
// Fix: values go only into a per-deploy Secret (ownerReference to the Job, so GC'd
// with it); the Job reads them by secretKeyRef as YON_SECRET_<KEY>.
func TestSecretValuesNeverReturned(t *testing.T) {
	f := &fakeKube{}
	ts := newTestServer(t, f)
	code, body := call(t, ts, "POST", "/api/deploys", "yon-admins",
		`{"repo":"https://github.com/o/r","secrets":{"API_KEY":"s3cr3t"}}`)
	if code != http.StatusAccepted {
		t.Fatalf("POST = %d %s", code, body)
	}
	var resp struct{ ID string }
	json.Unmarshal([]byte(body), &resp)
	_, list := call(t, ts, "GET", "/api/deploys", "yon-admins", "")
	_, one := call(t, ts, "GET", "/api/deploys/"+resp.ID, "yon-admins", "")
	for name, b := range map[string]string{"POST": body, "list": list, "get": one} {
		if strings.Contains(b, "s3cr3t") {
			t.Errorf("%s response leaks the secret: %s", name, b)
		}
	}
	if len(f.created) != 2 {
		t.Fatalf("want Job + Secret created, got %d objects", len(f.created))
	}
	job, secret := string(f.created[0]), string(f.created[1])
	if strings.Contains(job, "s3cr3t") {
		t.Errorf("Job spec has the value: %s", job)
	}
	if !strings.Contains(job, `"name":"YON_SECRET_API_KEY","valueFrom":{"secretKeyRef":{"key":"API_KEY","name":"deploy-`+resp.ID+`"}}`) {
		t.Errorf("Job doesn't read API_KEY from its Secret: %s", job)
	}
	if !strings.Contains(secret, "s3cr3t") || !strings.Contains(secret, `"ownerReferences":[{"apiVersion":"batch/v1","kind":"Job","name":"deploy-`+resp.ID+`","uid":"uid-1"}]`) {
		t.Errorf("Secret isn't owned by the Job: %s", secret)
	}
}

func job(service string, status map[string]any) map[string]any {
	return map[string]any{
		"metadata": map[string]any{"name": "deploy-x", "labels": map[string]string{"yon.dev/deploy": "x", "yon.dev/service": service}},
		"status":   status,
	}
}

// Problem: double-click deploys build twice and race on the same values.yaml.
// Fix: a POST for a service with a Job still running is 409. Finished Jobs and
// other services don't block.
func TestOneRunningDeployPerService(t *testing.T) {
	done := map[string]any{"conditions": []map[string]string{{"type": "Complete", "status": "True"}}}
	ts := newTestServer(t, &fakeKube{jobs: []map[string]any{job("demo", map[string]any{"active": 1}), job("web", done)}})
	if got, body := call(t, ts, "POST", "/api/deploys", "yon-admins", demoDeploy); got != http.StatusConflict {
		t.Errorf("demo while running = %d %s, want 409", got, body)
	}
	if got, body := call(t, ts, "POST", "/api/deploys", "yon-admins", `{"repo":"https://github.com/o/web"}`); got != http.StatusAccepted {
		t.Errorf("web after its Job finished = %d %s, want 202", got, body)
	}
}

// Problem: a cross-site form POST (text/plain) rides the oauth2-proxy cookie,
// and the handler decoded its body as JSON anyway: CSRF into a deploy.
// Fix: anything but application/json is 415. A cross-origin JSON POST needs a
// CORS preflight, which the API never answers.
func TestDeployNeedsJSONContentType(t *testing.T) {
	ts := newTestServer(t, &fakeKube{})
	req, _ := http.NewRequest("POST", ts.URL+"/api/deploys", strings.NewReader(demoDeploy))
	req.Header.Set("Content-Type", "text/plain")
	req.Header.Set("X-Forwarded-User", "sam")
	req.Header.Set("X-Forwarded-Groups", "yon-admins")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnsupportedMediaType {
		t.Errorf("text/plain POST = %d, want 415", resp.StatusCode)
	}
}

// Problem: no push token means a deploy Job can only fail after a full build.
// Fix: kind-up annotates yon-system yon.dev/deploys=enabled when the token
// exists; without it POST is 503 and /api/me says deploysEnabled: false. The
// UI's service account never reads the token Secret itself.
func TestDeploysDisabledWithoutPushToken(t *testing.T) {
	ts := newTestServer(t, &fakeKube{disabled: true})
	if got, body := call(t, ts, "POST", "/api/deploys", "yon-admins", demoDeploy); got != http.StatusServiceUnavailable || !strings.Contains(body, "deploys disabled") {
		t.Errorf("POST without token = %d %s, want 503 deploys disabled", got, body)
	}
	if _, body := call(t, ts, "GET", "/api/me", "yon-admins", ""); !strings.Contains(body, `"deploysEnabled":false`) {
		t.Errorf("/api/me = %s", body)
	}
}

// Problem: on k3s the registry listens on the host's 127.0.0.1:5001 only, so a
// pod-network buildkitd can't push, and a Job without a target writes
// services/<name>, which k3s never syncs.
// Fix: with Target k3s the Job shares the host network, builds on the loopback
// buildkitd (clusters/k3s/addons/buildkit.yaml), pushes to localhost:5001 as
// is (no YON_PUSH_REGISTRY) and passes YON_TARGET so yon add writes
// platforms/yon/services/<name>. Kind's spec is unchanged.
func TestJobSpecOnK3s(t *testing.T) {
	env := func(spec map[string]any) map[string]string {
		c := spec["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)["containers"].([]map[string]any)[0]
		got := map[string]string{}
		for _, e := range c["env"].([]map[string]any) {
			if v, ok := e["value"].(string); ok {
				got[e["name"].(string)] = v
			}
		}
		return got
	}
	pod := func(spec map[string]any) map[string]any {
		return spec["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)
	}

	kind := (&Server{}).jobSpec("deploy-1", "1", "web", "", []string{"yon", "add"}, nil, "sam")
	if e := env(kind); e["YON_BUILDKIT"] != "tcp://buildkitd.yon-system:1234" || e["YON_PUSH_REGISTRY"] != "yon-registry:5000" || e["YON_TARGET"] != "" {
		t.Errorf("kind env = %v", e)
	}
	if _, ok := pod(kind)["hostNetwork"]; ok {
		t.Error("kind Job must stay on the pod network")
	}
	// buildkitd refuses a client without its certificate
	if v, _ := json.Marshal(pod(kind)["volumes"]); env(kind)["YON_BUILDKIT_TLS"] != "/etc/buildkit-tls" || !strings.Contains(string(v), `"secretName":"buildkit-client"`) {
		t.Errorf("kind Job has no buildkitd certificate: %s", v)
	}

	k3s := (&Server{Target: "k3s"}).jobSpec("deploy-1", "1", "web", "", []string{"yon", "add"}, nil, "sam")
	e := env(k3s)
	if e["YON_BUILDKIT"] != "tcp://127.0.0.1:1234" || e["YON_TARGET"] != "k3s" {
		t.Errorf("k3s env = %v", e)
	}
	if _, ok := e["YON_PUSH_REGISTRY"]; ok {
		t.Error("k3s: YON_PUSH_REGISTRY set, want localhost:5001 as is")
	}
	if _, ok := e["YON_BUILDKIT_TLS"]; ok || pod(k3s)["volumes"] != nil {
		t.Error("k3s: the loopback buildkitd has no certificate to mount")
	}
	if p := pod(k3s); p["hostNetwork"] != true || p["dnsPolicy"] != "ClusterFirstWithHostNet" {
		t.Errorf("k3s pod: hostNetwork=%v dnsPolicy=%v", p["hostNetwork"], p["dnsPolicy"])
	}
}

// Problem: on a server a deploy Job had Kind's env, so yon add wrote
// platforms/sandbox (never synced there) on Kind's hosts.
// Fix: Kind's in-cluster buildkitd and registry, plus YON_TARGET=server and the
// business's domain, platform and site from yon serve's own env.
func TestJobSpecOnServer(t *testing.T) {
	t.Setenv("YON_DOMAIN", "acme.example")
	t.Setenv("YON_PLATFORM", "acme")
	t.Setenv("YON_SITE", "onprem")
	t.Setenv("YON_TARGET", "server") // Site() reads it, as in the UI pod
	spec := (&Server{Target: "server"}).jobSpec("deploy-1", "1", "web", "", []string{"yon", "add"}, nil, "owner")
	pod := spec["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)
	got := map[string]string{}
	for _, e := range pod["containers"].([]map[string]any)[0]["env"].([]map[string]any) {
		if v, ok := e["value"].(string); ok {
			got[e["name"].(string)] = v
		}
	}
	want := map[string]string{
		"YON_TARGET": "server", "YON_DOMAIN": "acme.example", "YON_PLATFORM": "acme", "YON_SITE": "onprem",
		"YON_BUILDKIT": "tcp://buildkitd.yon-system:1234", "YON_PUSH_REGISTRY": "yon-registry:5001",
		"YON_PULL_REGISTRY": "yon-registry:5000", "YON_BUILDKIT_TLS": "/etc/buildkit-tls",
	}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s = %q, want %q", k, got[k], v)
		}
	}
	if _, ok := pod["hostNetwork"]; ok {
		t.Error("server Job must stay on the pod network")
	}
}

// Problem: the API listed projects, a word ADR 0001 retires, so the UI couldn't
// show platforms holding projects.
// Fix: /api/platforms lists platforms with their projects; /api/platforms/{p}
// and /api/projects/{p} return one (404 when unknown); /api/tenants is gone;
// /api/services/{name}?project= scopes a service lookup.
// Context: phase 1 of the platform model: reads only, no cluster change.
func TestPlatformRoutes(t *testing.T) {
	ts := newTestServer(t, &fakeKube{})
	code, body := call(t, ts, "GET", "/api/platforms", "yon-admins", "")
	var ps []PlatformView
	if err := json.Unmarshal([]byte(body), &ps); code != http.StatusOK || err != nil || len(ps) != 3 || ps[0].Name != "media" {
		t.Fatalf("/api/platforms = %d %s", code, body)
	}
	for path, want := range map[string]int{
		"/api/platforms/media":                 http.StatusOK,
		"/api/platforms/nope":                  http.StatusNotFound,
		"/api/projects/media":                  http.StatusOK,
		"/api/projects/nope":                   http.StatusNotFound,
		"/api/tenants":                         http.StatusNotFound,
		"/api/services/jellyfin?project=media": http.StatusOK,
		"/api/services/jellyfin?project=diun":  http.StatusNotFound,
	} {
		if got, body := call(t, ts, "GET", path, "yon-admins", ""); got != want {
			t.Errorf("GET %s = %d %s, want %d", path, got, body, want)
		}
	}
	_, body = call(t, ts, "GET", "/api/projects/media", "yon-admins", "")
	if !strings.Contains(body, `"platform":"media"`) || !strings.Contains(body, `"flags":[{"severity":"warn","reason":"quota near: pods"}]`) {
		t.Errorf("/api/projects/media = %s", body)
	}
}

// Problem: the New service form lives on a project page, but a deploy always
// landed in platforms/<p>/services/<name>, outside every project.
// Fix: DeployRequest.Project becomes `yon add --project <project>`,
// validated like a name; the Job is labelled yon.dev/project so the Deploy page links back.
// Context: an unknown project fails inside the Job (yon add: "no project"),
// where the deploy log shows it.
func TestDeployIntoProject(t *testing.T) {
	got, err := JobArgv(DeployRequest{Repo: "https://github.com/o/r", Project: "media"})
	if want := []string{"yon", "add", "https://github.com/o/r", "--name", "r", "--project", "media"}; err != nil || !slices.Equal(got, want) {
		t.Errorf("JobArgv = %q, %v; want %q", got, err, want)
	}
	if argv, err := JobArgv(DeployRequest{Repo: "https://github.com/o/r", Project: "media --dir /etc"}); err == nil {
		t.Errorf("bad project accepted: %q", argv)
	}
	f := &fakeKube{}
	ts := newTestServer(t, f)
	if code, body := call(t, ts, "POST", "/api/deploys", "yon-admins", `{"repo":"https://github.com/o/r","project":"media"}`); code != http.StatusAccepted {
		t.Fatalf("POST = %d %s", code, body)
	}
	if !strings.Contains(string(f.created[0]), `"yon.dev/project":"media"`) {
		t.Errorf("Job isn't labelled with its project: %s", f.created[0])
	}
	if _, body := call(t, ts, "GET", "/api/deploys", "yon-admins", ""); !strings.Contains(body, `"project":"media"`) {
		t.Errorf("deploy list lacks the project: %s", body)
	}
}

// Problem: a deploy ran blind: the UI showed Running, then Failed, never why.
// Fix: GET /api/deploys/{id}/logs returns the Job's log tail as text/plain.
// The id must look like one startJob makes (10 hex chars) before it reaches
// kubectl's argv; an unknown deploy is 404.
// Context: polled by the Deploy page every 2 s while the Job runs; the Kubectl
// seam returns []byte, so no streaming.
func TestDeployLogs(t *testing.T) {
	f := &fakeKube{jobs: []map[string]any{job("demo", map[string]any{"active": 1})}}
	f.jobs[0]["metadata"].(map[string]any)["labels"].(map[string]string)["yon.dev/deploy"] = "0123456789"
	ts := newTestServer(t, f)
	code, body := call(t, ts, "GET", "/api/deploys/0123456789/logs", "yon-admins", "")
	if code != http.StatusOK || body != "step 1/3 build\n" {
		t.Errorf("logs = %d %q", code, body)
	}
	if want := "-n yon-system logs job/deploy-0123456789 --tail=1000"; len(f.logs) != 1 || f.logs[0] != want {
		t.Errorf("kubectl calls = %q, want [%q]", f.logs, want)
	}
	for path, want := range map[string]int{
		"/api/deploys/abcdefabcd/logs":    http.StatusNotFound,
		"/api/deploys/..%2Fx/logs":        http.StatusBadRequest,
		"/api/deploys/0123456789--x/logs": http.StatusBadRequest,
	} {
		if got, body := call(t, ts, "GET", path, "yon-admins", ""); got != want {
			t.Errorf("GET %s = %d %s, want %d", path, got, body, want)
		}
	}
	if len(f.logs) != 1 {
		t.Errorf("bad or unknown ids reached kubectl logs: %q", f.logs)
	}
}

// Problem: deploy Jobs carried notch names (ADR 0002 tier 2).
// Fix: the Job runs as yon-deployer, reads yon-git-push and commits as yon.
func TestJobSpecYonNames(t *testing.T) {
	spec := (&Server{}).jobSpec("deploy-1", "1", "web", "", []string{"yon", "add"}, nil, "sam")
	pod := spec["spec"].(map[string]any)["template"].(map[string]any)["spec"].(map[string]any)
	c := pod["containers"].([]map[string]any)[0]
	if pod["serviceAccountName"] != "yon-deployer" || c["name"] != "yon" {
		t.Errorf("sa=%v container=%v", pod["serviceAccountName"], c["name"])
	}
	for _, e := range c["env"].([]map[string]any) {
		switch e["name"] {
		case "GH_TOKEN":
			if ref := e["valueFrom"].(map[string]any)["secretKeyRef"].(map[string]string); ref["name"] != "yon-git-push" {
				t.Errorf("GH_TOKEN from %v", ref["name"])
			}
		case "GIT_CONFIG_VALUE_1", "GIT_CONFIG_VALUE_2":
			if strings.Contains(e["value"].(string), "notch") {
				t.Errorf("%v = %v", e["name"], e["value"])
			}
		}
	}
}

// Problem: reads were scoped to a group named after the project, which no real
// Keycloak group is, so platform users saw nothing.
// Fix: role(r, platform) reads the flat <platform>-viewer|-member|-admin groups;
// viewer or above on a platform reads its projects, services and deploys. The
// platform comes from the namespace label, never the request. yon-admins reads
// everything; another platform's resources are 404.
func TestReadsScopedToPlatformRoles(t *testing.T) {
	jobs := []map[string]any{job("jellyfin", nil), job("web", nil)}
	jobs[0]["metadata"].(map[string]any)["labels"].(map[string]string)["yon.dev/project"] = "media"
	f := &fakeKube{jobs: jobs}
	ts := newTestServer(t, f)
	same := []string{"/api/projects/media", "/api/projects/cookbooks", "/api/platforms/media", "/api/services/jellyfin?project=media"}
	other := []string{"/api/projects/diun", "/api/platforms/yon", "/api/services/diun"}
	for _, c := range []struct {
		groups              string
		seesSame, seesOther bool
	}{
		{"media-viewer", true, false},
		{"media-member", true, false},
		{"media-admin", true, false},
		{"journalist-admin", false, false},
		{"team-x,media", false, false}, // project-named groups no longer count
		{"yon-admins", true, true},
	} {
		for paths, ok := range map[*[]string]bool{&same: c.seesSame, &other: c.seesOther} {
			want := map[bool]int{true: http.StatusOK, false: http.StatusNotFound}[ok]
			for _, path := range *paths {
				if got, body := call(t, ts, "GET", path, c.groups, ""); got != want {
					t.Errorf("%s GET %s = %d %s, want %d", c.groups, path, got, body, want)
				}
			}
		}
		_, body := call(t, ts, "GET", "/api/deploys", c.groups, "")
		if strings.Contains(body, `"service":"jellyfin"`) != c.seesSame || strings.Contains(body, `"service":"web"`) != c.seesOther {
			t.Errorf("%s /api/deploys = %s", c.groups, body)
		}
		_, body = call(t, ts, "GET", "/api/services", c.groups, "")
		var st Status
		json.Unmarshal([]byte(body), &st)
		for _, s := range st.Services {
			if s.Platform != "media" && !c.seesOther {
				t.Errorf("%s sees %s/%s", c.groups, s.Platform, s.Name)
			}
		}
		if (len(st.Platform) != 0) != c.seesOther || (st.OtherURLs["argocd/argocd-server"] != "") != c.seesOther {
			t.Errorf("%s gets platform apps or ArgoCD's URL: %s", c.groups, body)
		}
	}
}

// Problem: the UI labelled every non-admin "viewer".
// Fix: /api/me carries the caller's role per platform, best group wins.
func TestMeListsRoles(t *testing.T) {
	ts := newTestServer(t, &fakeKube{})
	if _, body := call(t, ts, "GET", "/api/me", "media-viewer,media-member,ai-admin,team-x", ""); !strings.Contains(body, `"roles":{"ai":"admin","media":"member"}`) {
		t.Errorf("/api/me = %s", body)
	}
}

// Problem: unclaimed ingresses (ArgoCD, Grafana) listed every host to every user.
// Fix: non-admins keep only those in a namespace of a platform they see.
func TestOtherURLsScoped(t *testing.T) {
	st := Status{
		OtherURLs: map[string]string{"argocd/argocd": "https://argocd", "media/extra": "http://extra.home", "notes/x": "https://notes"},
		nsLabels: map[string]map[string]string{
			"media": {"yon.dev/project": "media", "yon.dev/platform": "media"},
			"notes": {"yon.dev/project": "notes", "yon.dev/platform": "journalist"},
		},
	}
	r := httptest.NewRequest("GET", "/", nil)
	r.Header.Set("X-Forwarded-Groups", "media-viewer")
	if got := visible(r, st).OtherURLs; len(got) != 1 || got["media/extra"] == "" {
		t.Errorf("media viewer's other URLs = %v", got)
	}
}

// Problem: only yon-admins could deploy, so a platform's own members couldn't
// ship their projects, and the deployer can write every yon-secrets key, so the
// API is the only boundary between platforms.
// Fix: POST /api/deploys is open to member or admin of the target project's
// platform, looked up from the project's namespace; non-admins must name an
// existing project. Viewers and other platforms get 403.
func TestMembersDeployTheirOwnPlatform(t *testing.T) {
	ts := newTestServer(t, &fakeKube{})
	repo := `{"repo":"https://github.com/o/r"`
	for _, c := range []struct {
		groups, body string
		want         int
	}{
		{"media-member", repo + `,"project":"media"}`, http.StatusAccepted},
		{"media-admin", repo + `,"project":"cookbooks"}`, http.StatusAccepted},
		{"media-member", repo + `,"project":"notes"}`, http.StatusForbidden},
		{"media-member,notes-viewer", repo + `,"project":"notes"}`, http.StatusForbidden},
		{"notes-member", repo + `,"project":"notes"}`, http.StatusAccepted},
		{"media-member", repo + `,"project":"nope"}`, http.StatusForbidden}, // no such project: no new platform from the form
		{"media-member", repo + `}`, http.StatusBadRequest},
		{"media-member", repo + `,"project":"diun"}`, http.StatusForbidden}, // a platform service's namespace, not a project
		{"media-viewer", repo + `,"project":"media"}`, http.StatusForbidden},
		{"team-x", repo + `,"project":"media"}`, http.StatusForbidden},
		{"yon-admins", repo + `}`, http.StatusAccepted},
	} {
		if got, body := call(t, ts, "POST", "/api/deploys", c.groups, c.body); got != c.want {
			t.Errorf("%s POST %s = %d %s, want %d", c.groups, c.body, got, body, c.want)
		}
	}
}

// Problem: the running-deploy check read the caller's filtered list, so a
// member never saw an admin's running deploy of the same service.
// Fix: the check reads every deploy Job.
func TestConflictCheckSeesEveryDeploy(t *testing.T) {
	j := job("r", map[string]any{"active": 1})
	j["metadata"].(map[string]any)["labels"].(map[string]string)["yon.dev/project"] = "media"
	ts := newTestServer(t, &fakeKube{jobs: []map[string]any{j}})
	if got, body := call(t, ts, "POST", "/api/deploys", "media-member", `{"repo":"https://github.com/o/r","project":"media"}`); got != http.StatusConflict {
		t.Errorf("POST while running = %d %s, want 409", got, body)
	}
}

// fixtureRepo is a cloned repo for repoNeeds: compose runs postgres, .env.example
// lists DATABASE_URL (YON injects it), PORT (likewise) and STRIPE_KEY (the user's).
func fixtureRepo(t *testing.T) string {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "compose.yaml"), []byte("services:\n  db:\n    image: postgres:16\n"), 0o644)
	os.WriteFile(filepath.Join(dir, ".env.example"), []byte("DATABASE_URL=\nPORT=8000\n# a comment\nSTRIPE_KEY=\n"), 0o644)
	return dir
}

func repoNeedsServer(t *testing.T, clone func(context.Context, string) (string, error)) *httptest.Server {
	s := &Server{Kubectl: (&fakeKube{t: t}).kubectl, Now: time.Now, Clone: clone}
	ts := httptest.NewServer(s.Handler())
	t.Cleanup(ts.Close)
	return ts
}

// Problem: a browser deploy silently skipped every .env.example key (the Job has no
// terminal and no value), so apps came up without their API keys.
// Fix: /api/repo-needs runs yon add's detection first, so the form can ask for the values.
func TestRepoNeedsDetectsPostgresAndSecrets(t *testing.T) {
	ts := repoNeedsServer(t, func(context.Context, string) (string, error) { return fixtureRepo(t), nil })
	code, body := call(t, ts, "GET", "/api/repo-needs?repo=https://github.com/o/shop", "yon-admins", "")
	if code != http.StatusOK {
		t.Fatalf("got %d: %s", code, body)
	}
	var got Needs
	json.Unmarshal([]byte(body), &got)
	if !got.Postgres || got.PostgresFrom != "compose.yaml" || !slices.Equal(got.Secrets, []string{"STRIPE_KEY"}) {
		t.Errorf("got %+v, want postgres from compose.yaml and secrets [STRIPE_KEY]", got)
	}
}

// Problem: the endpoint makes the pod clone an outside repo: any URL (file://, an
// internal host) or any viewer would turn it into a fetch-anything tool.
// Fix: admins only, and the same GitHub-only check as deploys, before any clone.
func TestRepoNeedsGuards(t *testing.T) {
	cloned := false
	ts := repoNeedsServer(t, func(context.Context, string) (string, error) { cloned = true; return fixtureRepo(t), nil })
	for _, c := range []struct {
		repo, groups string
		want         int
	}{
		{"https://github.com/o/shop", "yon-users", http.StatusForbidden},
		{"https://github.com/o/shop", "media-viewer", http.StatusForbidden},
		{"file:///etc", "yon-admins", http.StatusBadRequest},
		{"https://gitlab.internal/o/shop", "yon-admins", http.StatusBadRequest},
		{"https://github.com/o/../shop", "yon-admins", http.StatusBadRequest},
	} {
		if got, body := call(t, ts, "GET", "/api/repo-needs?repo="+url.QueryEscape(c.repo), c.groups, ""); got != c.want {
			t.Errorf("%s as %s = %d (%s), want %d", c.repo, c.groups, got, body, c.want)
		}
	}
	if cloned {
		t.Error("a rejected request still cloned")
	}
}

func TestRepoNeedsForMembers(t *testing.T) {
	ts := repoNeedsServer(t, func(context.Context, string) (string, error) { return fixtureRepo(t), nil })
	if got, body := call(t, ts, "GET", "/api/repo-needs?repo=https://github.com/o/shop", "ai-member", ""); got != http.StatusOK {
		t.Errorf("ai-member = %d %s, want 200", got, body)
	}
}

func TestRepoNeedsReportsCloneFailure(t *testing.T) {
	ts := repoNeedsServer(t, func(context.Context, string) (string, error) { return "", errors.New("repository not found") })
	code, body := call(t, ts, "GET", "/api/repo-needs?repo=https://github.com/o/private", "yon-admins", "")
	if code != http.StatusBadGateway || !strings.Contains(body, "repository not found") {
		t.Errorf("got %d %s, want 502 naming the git error", code, body)
	}
}

// Problem: a project could only be made from the CLI on the host (`yon project
// create`), so the UI's platform page had no way to add one (ui.md phase 5).
// Fix: POST /api/projects runs the same command in a deploy Job, write and push
// only (--no-wait): ArgoCD makes the namespace, RBAC and quota. yon-admins
// anywhere, a platform's admins on their own platform; members can't. Only into
// an existing platform. A taken namespace is 409; bad names are 400 before any Job exists.
func TestCreateProject(t *testing.T) {
	for _, c := range []struct {
		groups, body string
		want         int
	}{
		{"yon-admins", `{"name":"shop","platform":"notes"}`, http.StatusAccepted},
		// A new platform needs Keycloak groups and a Grafana org first (tests/keycloak.sh, grafana-platforms.sh)
		{"yon-admins", `{"name":"shop","platform":"shop"}`, http.StatusBadRequest},
		{"media-admin", `{"name":"shop","platform":"media"}`, http.StatusAccepted},
		{"media-member", `{"name":"shop","platform":"media"}`, http.StatusForbidden},
		{"media-admin", `{"name":"shop","platform":"notes"}`, http.StatusForbidden},
		{"yon-admins", `{"name":"media","platform":"media"}`, http.StatusConflict},
		{"yon-admins", `{"name":"diun","platform":"media"}`, http.StatusConflict},
		{"yon-admins", `{"name":"shop --dir /etc","platform":"media"}`, http.StatusBadRequest},
		{"yon-admins", `{"name":"shop","platform":""}`, http.StatusBadRequest},
	} {
		f := &fakeKube{}
		ts := newTestServer(t, f)
		if got, body := call(t, ts, "POST", "/api/projects", c.groups, c.body); got != c.want {
			t.Errorf("%s POST %s = %d %s, want %d", c.groups, c.body, got, body, c.want)
		}
		if c.want != http.StatusAccepted && len(f.created) > 0 {
			t.Errorf("%s POST %s created a Job", c.groups, c.body)
		}
	}
	f := &fakeKube{}
	ts := newTestServer(t, f)
	call(t, ts, "POST", "/api/projects", "media-admin", `{"name":"shop","platform":"media"}`)
	if want := `"yon","project","create","shop","--platform","media","--no-wait"]`; !strings.Contains(string(f.created[0]), want) {
		t.Errorf("Job argv lacks %s: %s", want, f.created[0])
	}
}

// Problem: Kubernetes expands $(VAR) in a container's env and command, so a build
// arg or login name of $(GH_TOKEN) became the Job's push token: in a build the
// deployer controls, or in a commit.
// Fix: jobSpec doubles every $ that came from a request.
func TestJobSpecKeepsDollarsLiteral(t *testing.T) {
	argv := []string{"yon", "add", "--build-arg", "X=$(GH_TOKEN)"}
	spec := (&Server{}).jobSpec("deploy-1", "1", "web", "", argv, nil, "$(GH_TOKEN)@acme.example")
	b, _ := json.Marshal(spec["spec"])
	for _, want := range []string{`"X=$$(GH_TOKEN)"`, `{"name":"YON_REQUESTED_BY","value":"$$(GH_TOKEN)@acme.example"}`} {
		if !strings.Contains(string(b), want) {
			t.Errorf("Job lacks %s:\n%s", want, b)
		}
	}
}

// The commit's Requested-by comes from the login headers, for every Job the UI starts.
func TestJobsNameTheRequester(t *testing.T) {
	for path, body := range map[string]string{
		"/api/deploys":  demoDeploy,
		"/api/projects": `{"name":"shop","platform":"notes"}`,
	} {
		f := &fakeKube{}
		if code, out := call(t, newTestServer(t, f), "POST", path, "yon-admins", body); code != http.StatusAccepted {
			t.Fatalf("%s = %d %s", path, code, out)
		}
		if !strings.Contains(string(f.created[0]), `{"name":"YON_REQUESTED_BY","value":"sam"}`) {
			t.Errorf("%s: Job doesn't name sam: %s", path, f.created[0])
		}
	}
}

func TestMeNamesTheSite(t *testing.T) {
	onServer(t, "onprem")
	if _, body := call(t, newTestServer(t, &fakeKube{}), "GET", "/api/me", "yon-admins", ""); !strings.Contains(body, `"site":"onprem"`) {
		t.Errorf("/api/me = %s", body)
	}
}
