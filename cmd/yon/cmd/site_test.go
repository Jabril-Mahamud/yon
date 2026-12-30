package cmd

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const webYAML = `service:
  name: web
  deployment:
    containers:
      app:
        env: []
  secrets:
    - API_KEY
`

func siteValues(site, tag string) string {
	return "service:\n  endpoints:\n    internal:\n      hosts: [web." + site + ".acme.example]\n  deployment:\n    containers:\n      app:\n        image:\n          ref: localhost:5001/web:" + tag + "\n"
}

// webAt commits service web with the given sites and returns its dir.
func webAt(t *testing.T, root string, git func(string, ...string) string, sites ...string) string {
	t.Helper()
	dir := filepath.Join(root, "platforms", "acme", "services", "web")
	writeFile(t, filepath.Join(dir, "service.yaml"), webYAML)
	for _, s := range sites {
		writeFile(t, filepath.Join(dir, s, "values.yaml"), siteValues(s, "aaa"))
	}
	git(root, "add", ".")
	git(root, "commit", "-qm", "add web")
	git(root, "push", "-q", "origin", "main")
	return dir
}

// yon add at a second site: its values.yaml only, with the secrets service.yaml
// asks for, which this cluster doesn't have yet.
func TestAddJoinsAnotherSitesService(t *testing.T) {
	root, origin, git := testRepo(t)
	fake, _ := fakeBins(t)
	webAt(t, root, git, "onprem")
	src := filepath.Join(t.TempDir(), "web")
	writeFile(t, filepath.Join(src, "Dockerfile"), "FROM scratch\n")
	git(filepath.Dir(src), "init", "-q", "web")
	git(src, "add", ".")
	git(src, "commit", "-qm", "one")
	resetAddFlags(t)
	atSite(t, "cloud")

	addDryRun = true
	out, err := stdout(t, func() error { return runAdd(nil, []string{src}) })
	if err != nil || !strings.Contains(out, "web/cloud/values.yaml") || strings.Contains(out, "service.yaml") {
		t.Fatalf("dry run = %q (%v), want cloud/values.yaml only", out, err)
	}
	addDryRun = false

	r, w, _ := os.Pipe()
	w.Close()
	old := os.Stdin
	os.Stdin = r
	t.Cleanup(func() { os.Stdin = old })
	if err := runAdd(nil, []string{src}); err == nil || !strings.Contains(err.Error(), "API_KEY") {
		t.Fatalf("add without the declared secret = %v, want an error naming API_KEY", err)
	}
	t.Setenv("YON_SECRET_API_KEY", "s3cret")
	if err := runAdd(nil, []string{src}); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(filepath.Join(fake, "stdin")); !strings.Contains(string(b), "API_KEY") {
		t.Errorf("API_KEY not stored in this cluster: %q", b)
	}
	if got := lastSubjects(git, origin, "1"); got[0] != "feat: add web service to site cloud" {
		t.Errorf("origin head %q", got[0])
	}
	if got := strings.TrimSpace(git(origin, "show", "--format=", "--name-only", "main")); got != "platforms/acme/services/web/cloud/values.yaml" {
		t.Errorf("commit touched %q, want this site's values.yaml only", got)
	}
}

// A repo whose build no longer matches the shared service.yaml can't join.
func TestAddRefusesUnknownContainer(t *testing.T) {
	root, _, git := testRepo(t)
	_, calls := fakeBins(t)
	webAt(t, root, git, "onprem")
	src := filepath.Join(t.TempDir(), "web")
	for _, c := range []string{"backend", "frontend"} {
		writeFile(t, filepath.Join(src, c, "Dockerfile"), "FROM scratch\n")
	}
	resetAddFlags(t)
	atSite(t, "cloud")
	if err := runAdd(nil, []string{src}); err == nil || !strings.Contains(err.Error(), "no such container") {
		t.Errorf("add = %v, want a refusal before the build", err)
	}
	if strings.Contains(calls(), "docker") {
		t.Errorf("built anyway:\n%s", calls())
	}
}

// rm at one site leaves the other alone; the last site takes the service along.
// The checkout is stale: another site joined on origin after it was pulled.
func TestRmKeepsOtherSites(t *testing.T) {
	root, origin, git := testRepo(t)
	fake, calls := fakeBins(t)
	writeFile(t, filepath.Join(fake, "kubectl.out"), `{"items":[]}`)
	dir := webAt(t, root, git, "onprem")
	other := filepath.Join(t.TempDir(), "other")
	git(root, "clone", "-q", origin, other)
	writeFile(t, filepath.Join(other, "platforms", "acme", "services", "web", "cloud", "values.yaml"), siteValues("cloud", "aaa"))
	git(other, "add", ".")
	git(other, "commit", "-qm", "join cloud")
	git(other, "push", "-q", "origin", "main")
	rmYes = true
	t.Cleanup(func() { rmYes = false })

	atSite(t, "lab")
	if err := rmCmd.RunE(rmCmd, []string{"web"}); err == nil || strings.Contains(calls(), "delete") {
		t.Fatalf("rm at a site that never had web = %v:\n%s", err, calls())
	}

	atSite(t, "onprem")
	if err := rmCmd.RunE(rmCmd, []string{"web"}); err != nil {
		t.Fatal(err)
	}
	files := git(origin, "ls-tree", "-r", "--name-only", "main", "platforms/acme")
	if files != "platforms/acme/services/web/cloud/values.yaml\nplatforms/acme/services/web/service.yaml\n" {
		t.Errorf("origin after rm at onprem:\n%s", files)
	}
	if got := lastSubjects(git, origin, "1"); got[0] != "feat: remove web service from site onprem" {
		t.Errorf("origin head %q", got[0])
	}
	// This cluster's own copy of the secret: cloud has its own
	if !strings.Contains(calls(), "delete secret web-secrets") {
		t.Errorf("source secret not deleted:\n%s", calls())
	}

	atSite(t, "cloud")
	if err := rmCmd.RunE(rmCmd, []string{"web"}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(dir); !os.IsNotExist(err) {
		t.Errorf("last site gone, service dir still there: %v", err)
	}
}

// service.yaml is shared: undeclaring a key would take it from the other site's pods.
func TestSecretRmRefusesWhileAnotherSiteNeedsIt(t *testing.T) {
	root, origin, git := testRepo(t)
	_, calls := fakeBins(t)
	webAt(t, root, git, "onprem", "cloud")
	atSite(t, "onprem")
	if err := runSecretRm(nil, []string{"web", "API_KEY"}); err == nil || !strings.Contains(err.Error(), "cloud") {
		t.Errorf("secret rm = %v, want a refusal naming cloud", err)
	}
	if got := lastSubjects(git, origin, "1"); got[0] != "add web" || strings.Contains(calls(), "patch") {
		t.Errorf("changed something: %q\n%s", got[0], calls())
	}
}

func TestProjectListCountsThisSitesServices(t *testing.T) {
	root, _, _ := testRepo(t)
	fake, _ := fakeBins(t)
	writeFile(t, filepath.Join(fake, "kubectl.out"), `{"items":[]}`)
	p := filepath.Join(root, "platforms", "acme", "projects", "shop")
	writeFile(t, filepath.Join(p, "project.yaml"), "project:\n  name: shop\n")
	for svc, site := range map[string]string{"a": "onprem", "b": "cloud"} {
		writeFile(t, filepath.Join(p, "services", svc, "service.yaml"), "")
		writeFile(t, filepath.Join(p, "services", svc, site, "values.yaml"), "")
	}
	atSite(t, "cloud")
	output = "json"
	t.Cleanup(func() { output = "text" })
	out, err := stdout(t, func() error { return runProjectList(nil, nil) })
	if err != nil || !strings.Contains(strings.ReplaceAll(out, " ", ""), `"services":1`) {
		t.Errorf("project list at cloud = %s (%v), want 1 service", out, err)
	}
}

// A server's images are built on it, so an add from a laptop is refused. A
// business repo has no app-clients.sh: --auth is refused before the build, and a
// login another site declared joins, saying what registers it here.
func TestServerAuth(t *testing.T) {
	root, _, git := testRepo(t)
	_, calls := fakeBins(t)
	src := filepath.Join(t.TempDir(), "web")
	writeFile(t, filepath.Join(src, "Dockerfile"), "FROM scratch\n")
	git(filepath.Dir(src), "init", "-q", "web")
	git(src, "add", ".")
	git(src, "commit", "-qm", "one")
	resetAddFlags(t)
	atSite(t, "cloud")

	t.Setenv("YON_BUILDKIT", "") // the CLI on a laptop
	if err := runAdd(nil, []string{src}); err == nil || !strings.Contains(err.Error(), "https://yon.cloud.acme.example") || strings.Contains(calls(), "docker") {
		t.Fatalf("add from a laptop = %v, want a refusal naming the UI:\n%s", err, calls())
	}
	atSite(t, "cloud")

	addAuth = true
	if err := runAdd(nil, []string{src}); err == nil || !strings.Contains(err.Error(), "yon up") || strings.Contains(calls(), "docker") {
		t.Fatalf("add --auth = %v, want a refusal before the build:\n%s", err, calls())
	}
	addAuth = false

	dir := webAt(t, root, git, "onprem")
	writeFile(t, filepath.Join(dir, "service.yaml"), "service:\n  name: web\n  auth: true\n  deployment:\n    containers:\n      app: {}\n")
	git(root, "commit", "-qam", "login")
	git(root, "push", "-q", "origin", "main")
	out, err := stdout(t, func() error { return runAdd(nil, []string{src}) })
	if err != nil || !strings.Contains(out, "yon up") {
		t.Errorf("join a service with a login = %q (%v), want it deployed and yon up named", out, err)
	}
}
