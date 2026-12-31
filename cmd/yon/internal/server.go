package internal

import (
	"cmp"
	"context"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"maps"
	"mime"
	"net/http"
	"os"
	"os/exec"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"
)

// Server is `yon serve`: the UI's JSON API. It sits behind oauth2-proxy and
// trusts its X-Forwarded-* headers, so it must only listen on 127.0.0.1.
//
// ponytail: one kubectl call per read, no cache. Ceiling: a few hundred
// services or many users polling; then a 5 s cache, then client-go informers.
type Server struct {
	// Kubectl runs kubectl with stdin and returns stdout: the test seam.
	Kubectl func(stdin []byte, args ...string) ([]byte, error)
	// Image runs the deploy Jobs: the same YON image as the server.
	Image string
	// YonRepo is the GitOps repo the Jobs clone and push to.
	YonRepo string
	// Target is the cluster the Jobs run on (YON_TARGET): "k3s", "server" or Kind.
	Target string
	Now    func() time.Time
	// Clone shallow-clones a repo into a temp dir for /api/repo-needs: the test seam.
	// Nil is cloneShallow.
	Clone func(ctx context.Context, repo string) (string, error)
}

//go:embed index.html
var indexHTML []byte

// Hand-written: TestOpenAPIMatchesRoutes fails when it drifts from Handler.
//
//go:embed openapi.json
var openAPIJSON []byte

//go:embed docs.html
var docsHTML []byte

// DeployRequest is POST /api/deploys: `yon add` as a form.
type DeployRequest struct {
	Repo      string            `json:"repo"`
	Name      string            `json:"name"`
	Project   string            `json:"project,omitempty"`
	Postgres  bool              `json:"postgres"`
	Secrets   map[string]string `json:"secrets"`
	BuildArgs []string          `json:"buildArgs"`
}

// Deploy is one deploy Job, as the API lists it. Never carries secret values.
type Deploy struct {
	ID          string    `json:"id"`
	Service     string    `json:"service"`
	Project     string    `json:"project,omitempty"`
	Status      string    `json:"status"` // Pending, Running, Succeeded, Failed
	RequestedBy string    `json:"requestedBy"`
	Started     time.Time `json:"started,omitzero"`
	Finished    time.Time `json:"finished,omitzero"`
}

const (
	AdminGroup    = "yon-admins"
	deployNS      = "yon-system"
	deployLabel   = "yon.dev/deploy"
	serviceLabel  = "yon.dev/service"
	projectLabel  = "yon.dev/project"
	deploysOnAnno = "yon.dev/deploys"
)

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("ok\n")) })
	// Not "GET /": ServeMux rejects it next to the method-less "/api/" below.
	mux.HandleFunc("/", web)
	api := http.NewServeMux()
	api.HandleFunc("GET /api/me", s.me)
	api.HandleFunc("GET /api/services", s.services)
	api.HandleFunc("GET /api/services/{name}", s.service)
	api.HandleFunc("GET /api/platforms", s.listPlatforms)
	api.HandleFunc("GET /api/platforms/{platform}", s.platform)
	api.HandleFunc("GET /api/projects/{project}", s.project)
	api.HandleFunc("GET /api/deploys", s.deploys)
	api.HandleFunc("GET /api/deploys/{id}", s.deploy)
	api.HandleFunc("GET /api/deploys/{id}/logs", s.deployLogs)
	api.HandleFunc("POST /api/deploys", s.createDeploy)
	api.HandleFunc("POST /api/projects", s.createProject)
	api.HandleFunc("GET /api/schedules", s.schedules)
	api.HandleFunc("GET /api/repo-needs", s.repoNeeds)
	api.HandleFunc("GET /api/openapi.json", static("application/json", openAPIJSON))
	api.HandleFunc("GET /api/docs", static("text/html; charset=utf-8", docsHTML))
	mux.Handle("/api/", auth(api))
	return mux
}

func static(contentType string, body []byte) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", contentType)
		w.Write(body)
	}
}

// auth: any logged-in user reads (handlers scope that to their platforms, see
// sees); writes need yon-admins or member on some platform, and createDeploy
// checks the target's platform. Same groups as the apiserver's (v2 gotcha 13).
func auth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Forwarded-User") == "" {
			httpError(w, http.StatusUnauthorized, "not authenticated")
			return
		}
		if r.Method != http.MethodGet && !canDeploy(r) {
			httpError(w, http.StatusForbidden, "needs group "+AdminGroup+" or <platform>-member")
			return
		}
		next.ServeHTTP(w, r)
	})
}

func groups(r *http.Request) []string {
	var gs []string
	for g := range strings.SplitSeq(r.Header.Get("X-Forwarded-Groups"), ",") {
		if g = strings.TrimSpace(g); g != "" {
			gs = append(gs, g)
		}
	}
	return gs
}

func isAdmin(r *http.Request) bool { return slices.Contains(groups(r), AdminGroup) }

// Role is the caller's standing on one platform. Ordered: a check is role >= RoleViewer.
type Role int

const (
	RoleNone Role = iota
	RoleViewer
	RoleMember
	RoleAdmin
)

var roleNames = [...]string{"none", "viewer", "member", "admin"}

func (ro Role) String() string { return roleNames[ro] }

// platformRole reads a flat Keycloak group, <platform>-viewer|-member|-admin.
// yon-admins isn't one: "admins" isn't a role suffix.
func platformRole(g string) (string, Role, bool) {
	for ro := RoleViewer; ro <= RoleAdmin; ro++ {
		if p, ok := strings.CutSuffix(g, "-"+ro.String()); ok && p != "" {
			return p, ro, true
		}
	}
	return "", RoleNone, false
}

// role is the caller's best role on a platform; yon-admins is admin everywhere.
// The platform must come from the cluster (namespace labels), never the request.
func role(r *http.Request, platform string) Role {
	if isAdmin(r) {
		return RoleAdmin
	}
	best := RoleNone
	for _, g := range groups(r) {
		if p, ro, ok := platformRole(g); ok && p == platform {
			best = max(best, ro)
		}
	}
	return best
}

// roles is every platform the caller has a group on, for /api/me.
func roles(r *http.Request) map[string]string {
	out := map[string]string{}
	for _, g := range groups(r) {
		if p, _, ok := platformRole(g); ok {
			out[p] = role(r, p).String()
		}
	}
	return out
}

// canDeploy: yon-admins, or member or above on some platform. Which platform is
// the handler's check.
func canDeploy(r *http.Request) bool {
	if isAdmin(r) {
		return true
	}
	for _, ro := range roles(r) {
		if ro == RoleMember.String() || ro == RoleAdmin.String() {
			return true
		}
	}
	return false
}

// sees: viewer or above on the platform reads it; admins read all.
// Not-yours is 404, not 403, so a project's name doesn't leak either.
func sees(r *http.Request, platform string) bool { return role(r, platform) >= RoleViewer }

// visible trims a status to the caller's platforms. Platform apps are the
// operator's concern, so only admins get them; other URLs (ArgoCD, Grafana...)
// only where they sit in a namespace the caller sees.
func visible(r *http.Request, st Status) Status {
	if isAdmin(r) {
		return st
	}
	st.Services = slices.DeleteFunc(st.Services, func(v ServiceView) bool { return !sees(r, v.Platform) })
	st.Platform = []AppView{}
	seen := map[string]bool{}
	for _, v := range st.Services {
		seen[v.Namespace] = true
	}
	urls := map[string]string{}
	for k, u := range st.OtherURLs {
		ns, _, _ := strings.Cut(k, "/")
		if p, _ := st.scope(ns); seen[ns] || (st.nsLabels[ns]["yon.dev/project"] != "" && sees(r, p)) {
			urls[k] = u
		}
	}
	st.OtherURLs = urls
	return st
}

// user is who the deploy annotation names: the email when oauth2-proxy has one.
func user(r *http.Request) string {
	if e := r.Header.Get("X-Forwarded-Email"); e != "" {
		return e
	}
	return r.Header.Get("X-Forwarded-User")
}

func (s *Server) me(w http.ResponseWriter, r *http.Request) {
	on, err := s.deploysEnabled()
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"user": user(r), "groups": groups(r), "admin": isAdmin(r), "roles": roles(r), "deploysEnabled": on, "site": Site(),
	})
}

func (s *Server) get(args ...string) ([]byte, error) { return s.Kubectl(nil, args...) }

func (s *Server) services(w http.ResponseWriter, r *http.Request) {
	st, err := ReadStatus(s.get, s.Now())
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, visible(r, st))
}

func (s *Server) service(w http.ResponseWriter, r *http.Request) {
	st, err := ReadStatus(s.get, s.Now())
	if err != nil {
		s.fail(w, err)
		return
	}
	svc, err := FindService(visible(r, st), r.PathValue("name"), r.URL.Query().Get("project"))
	if err != nil {
		httpError(w, http.StatusNotFound, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, svc)
}

// platforms reads status and quotas: every platform route is a view of it.
func (s *Server) platforms(r *http.Request) ([]PlatformView, error) {
	st, err := ReadStatus(s.get, s.Now())
	if err != nil {
		return nil, err
	}
	qRaw, err := s.get("get", "resourcequotas", "-A", "-o", "json")
	if err != nil {
		return nil, err
	}
	peaks, err := QuotaPeaks(qRaw)
	if err != nil {
		return nil, err
	}
	ps := []PlatformView{}
	for _, p := range Platforms(st, peaks) {
		if sees(r, p.Name) {
			ps = append(ps, p)
		}
	}
	return ps, nil
}

func (s *Server) listPlatforms(w http.ResponseWriter, r *http.Request) {
	ps, err := s.platforms(r)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, ps)
}

func (s *Server) platform(w http.ResponseWriter, r *http.Request) {
	ps, err := s.platforms(r)
	if err != nil {
		s.fail(w, err)
		return
	}
	for _, p := range ps {
		if p.Name == r.PathValue("platform") {
			writeJSON(w, http.StatusOK, p)
			return
		}
	}
	httpError(w, http.StatusNotFound, "no platform "+r.PathValue("platform"))
}

// project: a project is one namespace, so its name is unique across platforms.
func (s *Server) project(w http.ResponseWriter, r *http.Request) {
	ps, err := s.platforms(r)
	if err != nil {
		s.fail(w, err)
		return
	}
	for _, p := range ps {
		for _, pv := range p.Projects {
			if pv.Name == r.PathValue("project") {
				writeJSON(w, http.StatusOK, pv)
				return
			}
		}
	}
	httpError(w, http.StatusNotFound, "no project "+r.PathValue("project"))
}

type jobJSON struct {
	Metadata struct {
		Name        string
		Labels      map[string]string
		Annotations map[string]string
	}
	Status struct {
		Active         int
		StartTime      time.Time
		CompletionTime time.Time
		Conditions     []struct{ Type, Status string }
	}
}

// allDeploys is every deploy Job, unfiltered: for checks, never for responses.
func (s *Server) allDeploys() ([]Deploy, error) {
	raw, err := s.get("-n", deployNS, "get", "jobs", "-l", deployLabel, "-o", "json")
	if err != nil {
		return nil, err
	}
	var jobs list[jobJSON]
	if err := json.Unmarshal(raw, &jobs); err != nil {
		return nil, err
	}
	ds := []Deploy{}
	for _, j := range jobs.Items {
		ds = append(ds, toDeploy(j))
	}
	sort.SliceStable(ds, func(i, k int) bool { return ds[i].Started.After(ds[k].Started) })
	return ds, nil
}

// listDeploys is the deploys on the caller's platforms.
func (s *Server) listDeploys(r *http.Request) ([]Deploy, error) {
	ds, err := s.allDeploys()
	if err != nil {
		return nil, err
	}
	platformOf, err := s.platformOf()
	if err != nil {
		return nil, err
	}
	return slices.DeleteFunc(ds, func(d Deploy) bool { p, _ := platformOf(d.Project); return !sees(r, p) }), nil
}

// platformOf maps a deploy's project to its platform by the namespace's
// yon.dev/platform label, as yon add places it (ResolvePlatform): no project is
// the default platform, a project with no namespace yet gets one named after it.
// exists: the project has its namespace (yon.dev/project label).
func (s *Server) platformOf() (func(project string) (platform string, exists bool), error) {
	raw, err := s.get("get", "namespaces", "-o", "json")
	if err != nil {
		return nil, err
	}
	labels, err := parseNamespaces(raw)
	if err != nil {
		return nil, err
	}
	st := Status{nsLabels: labels}
	return func(project string) (string, bool) {
		if _, ok := labels[project]; ok {
			p, _ := st.scope(project)
			return p, labels[project]["yon.dev/project"] == project
		}
		if s.Target != "k3s" {
			return "sandbox", false // Kind syncs platforms/sandbox only
		}
		return cmp.Or(project, "yon"), false
	}, nil
}

func toDeploy(j jobJSON) Deploy {
	d := Deploy{
		ID: j.Metadata.Labels[deployLabel], Service: j.Metadata.Labels[serviceLabel], Project: j.Metadata.Labels[projectLabel],
		RequestedBy: j.Metadata.Annotations["yon.dev/requested-by"],
		Started:     j.Status.StartTime, Finished: j.Status.CompletionTime, Status: "Pending",
	}
	if j.Status.Active > 0 {
		d.Status = "Running"
	}
	for _, c := range j.Status.Conditions {
		if c.Status != "True" {
			continue
		}
		switch c.Type {
		case "Complete":
			d.Status = "Succeeded"
		case "Failed":
			d.Status = "Failed"
		}
	}
	return d
}

func (s *Server) deploys(w http.ResponseWriter, r *http.Request) {
	ds, err := s.listDeploys(r)
	if err != nil {
		s.fail(w, err)
		return
	}
	writeJSON(w, http.StatusOK, ds)
}

func (s *Server) deploy(w http.ResponseWriter, r *http.Request) {
	ds, err := s.listDeploys(r)
	if err != nil {
		s.fail(w, err)
		return
	}
	for _, d := range ds {
		if d.ID == r.PathValue("id") {
			writeJSON(w, http.StatusOK, d)
			return
		}
	}
	httpError(w, http.StatusNotFound, "no deploy "+r.PathValue("id"))
}

var deployID = regexp.MustCompile(`^[0-9a-f]{10}$`) // startJob's 5 random bytes

// deployLogs is the Job's log tail.
// ponytail: polled tail, not a stream. The Kubectl seam returns []byte; switch
// to a streaming exec when 2 s polling feels slow.
func (s *Server) deployLogs(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !deployID.MatchString(id) {
		httpError(w, http.StatusBadRequest, "bad deploy id")
		return
	}
	ds, err := s.listDeploys(r)
	if err != nil {
		s.fail(w, err)
		return
	}
	i := slices.IndexFunc(ds, func(d Deploy) bool { return d.ID == id })
	if i < 0 {
		httpError(w, http.StatusNotFound, "no deploy "+id)
		return
	}
	out, err := s.get("-n", deployNS, "logs", "job/deploy-"+id, "--tail=1000")
	// A Pending Job has no container to read yet: that's an empty log, not a failure.
	if err != nil && ds[i].Status != "Pending" {
		s.fail(w, err)
		return
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Write(out)
}

// deploysEnabled reads kind-up's annotation on yon-system: set only when the
// push token exists. The UI's service account never reads the token Secret.
func (s *Server) deploysEnabled() (bool, error) {
	raw, err := s.get("get", "namespace", deployNS, "-o", "json")
	if err != nil {
		return false, err
	}
	var ns struct {
		Metadata struct{ Annotations map[string]string }
	}
	err = json.Unmarshal(raw, &ns)
	return ns.Metadata.Annotations[deploysOnAnno] == "enabled", err
}

// writeRequest is the shared front of every write: a JSON body (CSRF: a
// cross-site form can send text/plain with the session cookie, but a JSON POST
// from another origin needs a preflight this API never answers), deploys on,
// and the body decoded into v. false means the response is already written.
func (s *Server) writeRequest(w http.ResponseWriter, r *http.Request, v any) bool {
	if ct, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type")); ct != "application/json" {
		httpError(w, http.StatusUnsupportedMediaType, "content-type must be application/json")
		return false
	}
	on, err := s.deploysEnabled()
	if err != nil {
		s.fail(w, err)
		return false
	}
	if !on {
		httpError(w, http.StatusServiceUnavailable, "deploys disabled: no push token (a token that can write to the repo holding platforms/, in $YON_HOME/github-push-token, then yon up)")
		return false
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(v); err != nil {
		httpError(w, http.StatusBadRequest, "bad json: "+err.Error())
		return false
	}
	return true
}

// ProjectRequest is the New project form.
type ProjectRequest struct {
	Name     string `json:"name"`
	Platform string `json:"platform"`
}

// createProject runs `yon project create` in a deploy Job, write and push only:
// ArgoCD makes the namespace, RBAC and quota. The Job is listed with the deploys
// (service and project both the new name). yon-admins anywhere; a platform's
// admins on their own platform.
func (s *Server) createProject(w http.ResponseWriter, r *http.Request) {
	var req ProjectRequest
	if !s.writeRequest(w, r, &req) {
		return
	}
	if !ValidName(req.Name) || !ValidName(req.Platform) {
		httpError(w, http.StatusBadRequest, "name and platform must be lowercase letters, digits, dashes")
		return
	}
	if role(r, req.Platform) < RoleAdmin {
		httpError(w, http.StatusForbidden, "needs admin on platform "+req.Platform)
		return
	}
	raw, err := s.get("get", "namespaces", "-o", "json")
	if err != nil {
		s.fail(w, err)
		return
	}
	labels, err := parseNamespaces(raw)
	if err != nil {
		s.fail(w, err)
		return
	}
	// A new platform needs its Keycloak groups and Grafana org first (by hand, in git):
	// the form only adds projects to one that has a namespace already.
	if !slices.ContainsFunc(slices.Collect(maps.Values(labels)), func(l map[string]string) bool { return l["yon.dev/platform"] == req.Platform }) {
		httpError(w, http.StatusBadRequest, "no platform "+req.Platform)
		return
	}
	// A project is its namespace: any namespace of that name, project or not, blocks it.
	if _, taken := labels[req.Name]; taken {
		httpError(w, http.StatusConflict, "namespace "+req.Name+" already exists")
		return
	}
	argv := []string{"yon", "project", "create", req.Name, "--platform", req.Platform, "--no-wait"}
	id, err := s.startJob(DeployRequest{Project: req.Name}, req.Name, argv, user(r))
	if err != nil {
		s.fail(w, err)
		return
	}
	slog.Info("project create started", "id", id, "project", req.Name, "platform", req.Platform, "by", user(r))
	writeJSON(w, http.StatusAccepted, map[string]string{"id": id})
}

func (s *Server) createDeploy(w http.ResponseWriter, r *http.Request) {
	var req DeployRequest
	if !s.writeRequest(w, r, &req) {
		return
	}
	argv, err := JobArgv(req)
	if err != nil {
		httpError(w, http.StatusBadRequest, err.Error())
		return
	}
	if code, msg, err := s.mayDeploy(r, req.Project); err != nil {
		s.fail(w, err)
		return
	} else if code != 0 {
		httpError(w, code, msg)
		return
	}
	name := argv[4] // JobArgv: yon add <repo> --name <name>
	ds, err := s.allDeploys()
	if err != nil {
		s.fail(w, err)
		return
	}
	for _, d := range ds {
		if d.Service == name && d.Project == req.Project && (d.Status == "Running" || d.Status == "Pending") {
			// No id: the running deploy may be on a platform the caller can't see.
			httpError(w, http.StatusConflict, "a deploy of "+name+" is still running")
			return
		}
	}
	id, err := s.startJob(req, name, argv, user(r))
	if err != nil {
		s.fail(w, err)
		return
	}
	slog.Info("deploy started", "id", id, "service", name, "by", user(r))
	writeJSON(w, http.StatusAccepted, map[string]string{"id": id})
}

// mayDeploy: yon-admins deploy anywhere. Anyone else names an existing project
// (no project lands in platform yon; an unknown one would make a new platform),
// and needs member or above on its platform, read from the cluster. 0 is allowed.
// An unknown project is 403 like another platform's, so names don't leak.
func (s *Server) mayDeploy(r *http.Request, project string) (int, string, error) {
	if isAdmin(r) {
		return 0, "", nil
	}
	if project == "" {
		return http.StatusBadRequest, "project is required", nil
	}
	platformOf, err := s.platformOf()
	if err != nil {
		return 0, "", err
	}
	if p, ok := platformOf(project); !ok || role(r, p) < RoleMember {
		return http.StatusForbidden, "needs member on project " + project + "'s platform", nil
	}
	return 0, "", nil
}

// startJob creates the Job, then the Secret holding the values with the Job
// as owner, so both go when the Job's TTL runs out. The pod waits for the
// Secret (CreateContainerConfigError retries), so the order is safe.
func (s *Server) startJob(req DeployRequest, name string, argv []string, by string) (string, error) {
	b := make([]byte, 5)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	id := hex.EncodeToString(b)
	jobName := "deploy-" + id
	job, _ := json.Marshal(s.jobSpec(jobName, id, name, req.Project, argv, req.Secrets, by))
	out, err := s.Kubectl(job, "create", "-f", "-", "-o", "json")
	if err != nil {
		return "", err
	}
	if len(req.Secrets) == 0 {
		return id, nil
	}
	var created struct{ Metadata struct{ UID string } }
	if err := json.Unmarshal(out, &created); err != nil {
		return "", err
	}
	secret, _ := json.Marshal(map[string]any{
		"apiVersion": "v1", "kind": "Secret",
		"metadata": map[string]any{
			"name": jobName, "namespace": deployNS,
			"labels": map[string]string{deployLabel: id},
			"ownerReferences": []map[string]string{{
				"apiVersion": "batch/v1", "kind": "Job", "name": jobName, "uid": created.Metadata.UID,
			}},
		},
		"stringData": req.Secrets,
	})
	_, err = s.Kubectl(secret, "create", "-f", "-", "-o", "json")
	return id, err
}

// literal stops Kubernetes expanding $(VAR) in a container's env and command:
// "$(GH_TOKEN)" typed into a form would become the push token.
func literal(s string) string { return strings.ReplaceAll(s, "$", "$$") }

// buildkitTLS is where a deploy Job mounts its buildkitd client certificate.
const buildkitTLS = "/etc/buildkit-tls"

// Same container as tests/e2e/deploy-job/01-job.yaml. argv goes in as sh's
// positional args ("$@"), never inside the -c string: no field is ever parsed
// by a shell.
func (s *Server) jobSpec(jobName, id, service, project string, argv []string, secrets map[string]string, by string) map[string]any {
	env := []map[string]any{
		{"name": "YON_REPO", "value": s.YonRepo},
		{"name": "GH_TOKEN", "valueFrom": map[string]any{"secretKeyRef": map[string]string{"name": "yon-git-push", "key": "token"}}},
		// git reads the token through a helper: never in .git/config, argv or the spec.
		{"name": "GIT_CONFIG_COUNT", "value": "3"},
		{"name": "GIT_CONFIG_KEY_0", "value": "credential.helper"},
		{"name": "GIT_CONFIG_VALUE_0", "value": `!f() { echo username=x-access-token; echo "password=$GH_TOKEN"; }; f`},
		{"name": "GIT_CONFIG_KEY_1", "value": "user.name"},
		{"name": "GIT_CONFIG_VALUE_1", "value": "yon"},
		{"name": "GIT_CONFIG_KEY_2", "value": "user.email"},
		{"name": "GIT_CONFIG_VALUE_2", "value": "yon@yon.localhost"},
		// The Job is gone in a week: Publish puts the name in the commit.
		{"name": "YON_REQUESTED_BY", "value": literal(by)},
	}
	pod := map[string]any{"serviceAccountName": "yon-deployer", "restartPolicy": "Never"}
	var mounts []map[string]any
	if s.Target == "k3s" {
		// The registry and buildkitd bind the host's 127.0.0.1 (the LAN must
		// not reach either), so the Job shares the host network. localhost:5001
		// is the registry itself: no push name. YON_TARGET: platforms/yon/services.
		pod["hostNetwork"], pod["dnsPolicy"] = true, "ClusterFirstWithHostNet"
		env = append(env,
			map[string]any{"name": "YON_BUILDKIT", "value": "tcp://127.0.0.1:1234"},
			map[string]any{"name": "YON_TARGET", "value": "k3s"})
	} else {
		env = append(env,
			map[string]any{"name": "YON_BUILDKIT", "value": "tcp://buildkitd.yon-system:1234"},
			map[string]any{"name": "YON_BUILDKIT_TLS", "value": buildkitTLS})
		// buildkitd only takes clients with this certificate (addons/yon-system/buildkit.yaml)
		pod["volumes"] = []map[string]any{{"name": "buildkit-tls", "secret": map[string]any{"secretName": "buildkit-client"}}}
		mounts = []map[string]any{{"name": "buildkit-tls", "mountPath": buildkitTLS, "readOnly": true}}
		if s.Target != "server" {
			env = append(env, map[string]any{"name": "YON_PUSH_REGISTRY", "value": "yon-registry:5000"})
		} else {
			// Push and read ports differ there (clusters/server/addons/registry.yaml);
			// yon add writes the business's platform and this site on its domain, from yon serve's env.
			env = append(env,
				map[string]any{"name": "YON_PUSH_REGISTRY", "value": "yon-registry:5001"},
				map[string]any{"name": "YON_PULL_REGISTRY", "value": "yon-registry:5000"},
				map[string]any{"name": "YON_TARGET", "value": "server"},
				map[string]any{"name": "YON_DOMAIN", "value": ServerDomain()},
				map[string]any{"name": "YON_PLATFORM", "value": ServerPlatform()},
				map[string]any{"name": "YON_SITE", "value": Site()})
		}
	}
	for _, k := range slices.Sorted(maps.Keys(secrets)) {
		env = append(env, map[string]any{"name": "YON_SECRET_" + k, "valueFrom": map[string]any{
			"secretKeyRef": map[string]string{"name": jobName, "key": k}}})
	}
	command := []string{"sh", "-c", `git clone -q "$YON_REPO" /tmp/yon && cd /tmp/yon && exec "$@"`, "sh"}
	for _, a := range argv {
		command = append(command, literal(a))
	}
	pod["containers"] = []map[string]any{{
		"name": "yon", "image": s.Image, "imagePullPolicy": "Always",
		"command": command, "env": env, "volumeMounts": mounts,
	}}
	return map[string]any{
		"apiVersion": "batch/v1", "kind": "Job",
		"metadata": map[string]any{
			"name": jobName, "namespace": deployNS,
			"labels":      map[string]string{deployLabel: id, serviceLabel: service, projectLabel: project},
			"annotations": map[string]string{"yon.dev/requested-by": by},
		},
		"spec": map[string]any{
			"backoffLimit": 0,
			// A week of history; git log is the permanent record (ui.md risk 8).
			"ttlSecondsAfterFinished": 604800,
			"template": map[string]any{
				"metadata": map[string]any{"labels": map[string]string{deployLabel: id}},
				"spec":     pod,
			},
		},
	}
}

var (
	githubRepo = regexp.MustCompile(`^(https://github\.com/|git@github\.com:)[A-Za-z0-9_.-]+/[A-Za-z0-9_-][A-Za-z0-9_.-]*$`)
	buildArg   = regexp.MustCompile(`^([a-z0-9-]+:)?[A-Za-z_][A-Za-z0-9_]*=[^\n\r\x00]*$`)
)

// JobArgv is the trust boundary: the only place form input becomes a process.
// Every field is validated here, and argv is built here, never by a shell.
func JobArgv(r DeployRequest) ([]string, error) {
	if err := validRepo(r.Repo); err != nil {
		return nil, err
	}
	name := r.Name
	if name == "" {
		n, err := NameFrom(r.Repo)
		if err != nil {
			return nil, err
		}
		name = n
	}
	if !ValidName(name) {
		return nil, fmt.Errorf("%q isn't a valid service name (lowercase letters, digits, dashes)", name)
	}
	argv := []string{"yon", "add", r.Repo, "--name", name}
	if r.Project != "" {
		if !ValidName(r.Project) {
			return nil, fmt.Errorf("%q isn't a valid project name", r.Project)
		}
		argv = append(argv, "--project", r.Project)
	}
	if r.Postgres {
		argv = append(argv, "--postgres")
	}
	for _, k := range slices.Sorted(maps.Keys(r.Secrets)) {
		if !ValidSecretKey(k) {
			return nil, fmt.Errorf("secret %q isn't a valid env var name", k)
		}
		argv = append(argv, "--secret", k)
	}
	for _, a := range r.BuildArgs {
		if !buildArg.MatchString(a) {
			return nil, fmt.Errorf("build arg %q isn't [component:]KEY=VALUE", a)
		}
		argv = append(argv, "--build-arg", a)
	}
	return argv, nil
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func httpError(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]string{"error": msg})
}

// fail hides kubectl's stderr from the client; the log has it.
func (s *Server) fail(w http.ResponseWriter, err error) {
	slog.Error("request failed", "err", err)
	httpError(w, http.StatusInternalServerError, "cluster read failed")
}

// validRepo: GitHub only, the one check between a form field and git/argv.
func validRepo(repo string) error {
	if !githubRepo.MatchString(repo) || strings.Contains(repo, "..") {
		return errors.New("repo must be https://github.com/<owner>/<repo> or git@github.com:<owner>/<repo>")
	}
	return nil
}

// repoNeeds: what yon add would detect in a repo, before deploying it, so the form
// can ask for the secret values (a deploy Job has no terminal to prompt on).
// Deployers only (canDeploy), though it's a GET: it makes this pod clone an outside repo.
func (s *Server) repoNeeds(w http.ResponseWriter, r *http.Request) {
	if !canDeploy(r) {
		httpError(w, http.StatusForbidden, "needs group "+AdminGroup+" or <platform>-member")
		return
	}
	repo := r.URL.Query().Get("repo")
	if err := validRepo(repo); err != nil {
		httpError(w, http.StatusBadRequest, err.Error())
		return
	}
	clone := s.Clone
	if clone == nil {
		clone = cloneShallow
	}
	dir, err := clone(r.Context(), repo)
	if err != nil {
		httpError(w, http.StatusBadGateway, "clone failed: "+err.Error())
		return
	}
	defer os.RemoveAll(dir)
	writeJSON(w, http.StatusOK, RepoNeeds(dir))
}

// cloneShallow is Clone for a request: bounded, and never waiting on a password
// prompt (a private repo fails at once instead of hanging the form).
func cloneShallow(ctx context.Context, repo string) (string, error) {
	dir, err := os.MkdirTemp("", "yon-needs-")
	if err != nil {
		return "", err
	}
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	c := exec.CommandContext(ctx, "git", "clone", "--depth", "1", "--quiet", repo, dir)
	c.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
	if out, err := c.CombinedOutput(); err != nil {
		os.RemoveAll(dir)
		return "", fmt.Errorf("%w: %s", err, strings.TrimSpace(string(out)))
	}
	return dir, nil
}
