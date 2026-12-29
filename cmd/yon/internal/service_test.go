package internal

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func write(t *testing.T, dir, name, body string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestNameFrom(t *testing.T) {
	cases := map[string]string{
		"https://github.com/acme/My_App.git": "my-app",
		"git@github.com:acme/hello.git":      "hello",
		"./apps/web/":                        "web",
		"/src/api.v2":                        "api-v2",
	}
	for src, want := range cases {
		got, err := NameFrom(src)
		if err != nil || got != want {
			t.Errorf("NameFrom(%q) = %q, %v; want %q", src, got, err, want)
		}
	}
}

func TestNameFromDot(t *testing.T) {
	// Tests run in the package dir, so "." is .../internal.
	if got, err := NameFrom("."); got != "internal" {
		t.Errorf("NameFrom(\".\") = %q, %v; want internal", got, err)
	}
}

func TestNameFromRejectsInvalid(t *testing.T) {
	if _, err := NameFrom("/src/-bad-"); err == nil {
		t.Error("want error for name that isn't a DNS label")
	}
}

func TestIsRemote(t *testing.T) {
	for src, want := range map[string]bool{
		"https://github.com/a/b": true, "git@github.com:a/b.git": true, "./b": false, "/abs/b": false,
	} {
		if IsRemote(src) != want {
			t.Errorf("IsRemote(%q) != %v", src, want)
		}
	}
}

// Starters off GitHub often ship no Dockerfile: the stack still picks the port.
func TestDetectPortWithoutDockerfile(t *testing.T) {
	dir := t.TempDir()
	write(t, dir, "package.json", "{}")
	if p, err := DetectPort(dir); p != 3000 || err != nil {
		t.Errorf("port = %d, %v; want 3000", p, err)
	}
}

func TestHasDockerfile(t *testing.T) {
	dir := t.TempDir()
	if HasDockerfile(dir) {
		t.Error("empty dir has no Dockerfile")
	}
	write(t, dir, "Dockerfile", "FROM scratch\n")
	if !HasDockerfile(dir) {
		t.Error("want Dockerfile found")
	}
}

func TestDetectPortFromExpose(t *testing.T) {
	dir := t.TempDir()
	write(t, dir, "Dockerfile", "FROM python\n  expose 9000/tcp\n")
	write(t, dir, "package.json", "{}")
	if p, _ := DetectPort(dir); p != 9000 {
		t.Errorf("port = %d, want 9000", p)
	}
}

func TestDetectPortFromStack(t *testing.T) {
	for marker, want := range map[string]int{"package.json": 3000, "requirements.txt": 8000, "pyproject.toml": 8000, "go.mod": 8080, "Cargo.toml": 8080} {
		dir := t.TempDir()
		write(t, dir, "Dockerfile", "FROM scratch\n")
		write(t, dir, marker, "")
		if p, _ := DetectPort(dir); p != want {
			t.Errorf("%s: port = %d, want %d", marker, p, want)
		}
	}
}

func TestValidSecretKey(t *testing.T) {
	if !ValidSecretKey("APP_JWT_SECRET") || ValidSecretKey("bad-key") || ValidSecretKey("1X") {
		t.Error("secret keys must be env var names")
	}
}

func TestWriteService(t *testing.T) {
	root := t.TempDir()
	dir, err := WriteService(root, Service{Name: "hello", Port: 8000, Tag: "abc1234", Postgres: true, Secrets: []string{"APP_JWT_SECRET"}})
	if err != nil {
		t.Fatal(err)
	}
	svc, _ := os.ReadFile(filepath.Join(dir, "service.yaml"))
	vals, _ := os.ReadFile(filepath.Join(dir, "local", "values.yaml"))
	// PORT: buildpack-style starters listen on $PORT, not a fixed port.
	for _, want := range []string{"name: hello", "port: 8000", "postgres: true", "- APP_JWT_SECRET", "- name: PORT\n            value: \"8000\""} {
		if !strings.Contains(string(svc), want) {
			t.Errorf("service.yaml missing %q:\n%s", want, svc)
		}
	}
	for _, want := range []string{"hello.yon.localhost:8080", "ref: localhost:5001/hello:abc1234"} {
		if !strings.Contains(string(vals), want) {
			t.Errorf("values.yaml missing %q:\n%s", want, vals)
		}
	}
}

// auth lists OIDC_CLIENT_SECRET so the ExternalSecret syncs it; it's never prompted.
func TestWriteServiceAuth(t *testing.T) {
	dir, err := WriteService(t.TempDir(), Service{Name: "hello", Port: 8000, Tag: "abc1234", Auth: true, Secrets: []string{"API_KEY"}})
	if err != nil {
		t.Fatal(err)
	}
	svc, _ := os.ReadFile(filepath.Join(dir, "service.yaml"))
	if !strings.Contains(string(svc), "auth: true\n  secrets:\n    - API_KEY\n    - OIDC_CLIENT_SECRET\n") {
		t.Errorf("service.yaml missing auth and OIDC_CLIENT_SECRET:\n%s", svc)
	}
	dir, _ = WriteService(t.TempDir(), Service{Name: "hello", Port: 8000, Tag: "abc1234"})
	svc, _ = os.ReadFile(filepath.Join(dir, "service.yaml"))
	if strings.Contains(string(svc), "auth") || strings.Contains(string(svc), "OIDC") {
		t.Errorf("no auth, but service.yaml has it:\n%s", svc)
	}
}

func TestWriteServiceRefusesExisting(t *testing.T) {
	root := t.TempDir()
	s := Service{Name: "hello", Port: 8000}
	if _, err := WriteService(root, s); err != nil {
		t.Fatal(err)
	}
	if _, err := WriteService(root, s); err == nil {
		t.Error("want error when services/hello exists")
	}
}

// The generated files are only useful if the chart accepts them.
func TestWriteServiceRendersWithChart(t *testing.T) {
	if _, err := exec.LookPath("helm"); err != nil {
		t.Skip("helm not installed")
	}
	mono := Service{Name: "mono", Tag: "abc1234", Postgres: true, Components: []Component{
		{Name: "backend", Port: 8001, Path: "/api"}, {Name: "frontend", Port: 3001, Path: "/"}}}
	for _, s := range []Service{{Name: "plain", Port: 3000, Tag: "abc1234"}, {Name: "full", Port: 8000, Tag: "abc1234", Postgres: true, Secrets: []string{"A", "B"}}, {Name: "authed", Port: 8000, Tag: "abc1234", Auth: true}, mono} {
		dir, err := WriteService(t.TempDir(), s)
		if err != nil {
			t.Fatal(err)
		}
		out, err := exec.Command("helm", "template", s.Name, "../../../charts/yon-service",
			"-f", filepath.Join(dir, "service.yaml"), "-f", filepath.Join(dir, "local", "values.yaml")).CombinedOutput()
		if err != nil {
			t.Fatalf("%s: helm template: %v\n%s", s.Name, err, out)
		}
	}
}

func TestWriteServiceComponents(t *testing.T) {
	dir, err := WriteService(t.TempDir(), Service{Name: "journal", Tag: "abc1234", Components: []Component{
		{Name: "backend", Port: 8001, Path: "/api"}, {Name: "frontend", Port: 3001, Path: "/"}}})
	if err != nil {
		t.Fatal(err)
	}
	svc, _ := os.ReadFile(filepath.Join(dir, "service.yaml"))
	vals, _ := os.ReadFile(filepath.Join(dir, "local", "values.yaml"))
	for _, want := range []string{"name: http-backend", "path: /api", "targetPort: frontend", "containerPort: 3001", "value: \"8001\""} {
		if !strings.Contains(string(svc), want) {
			t.Errorf("service.yaml missing %q:\n%s", want, svc)
		}
	}
	for _, want := range []string{"ref: localhost:5001/journal-backend:abc1234", "ref: localhost:5001/journal-frontend:abc1234"} {
		if !strings.Contains(string(vals), want) {
			t.Errorf("values.yaml missing %q:\n%s", want, vals)
		}
	}
}

// k3s syncs every platform but sandbox (clusters/k3s/addons/homelab.yaml), so
// a service with no project lands in yon's, a new project in a platform of its
// own, with a plain-http *.home host; Kind syncs sandbox only.
func TestAddOnK3sWritesHomelab(t *testing.T) {
	s := Service{Name: "demo", Port: 8000, Tag: "abc1234", Postgres: true}

	t.Setenv("YON_HOME", t.TempDir())
	setTarget(t, "k3s\n")
	root := t.TempDir()
	dir, err := WriteService(root, s)
	if err != nil {
		t.Fatal(err)
	}
	if want := filepath.Join(root, "platforms", "yon", "services", "demo"); dir != want {
		t.Errorf("k3s service dir = %s; want %s", dir, want)
	}
	vals, _ := os.ReadFile(filepath.Join(dir, "local", "values.yaml"))
	for _, want := range []string{"hosts: [demo.home]", "tls: false"} {
		if !strings.Contains(string(vals), want) {
			t.Errorf("k3s values.yaml missing %q:\n%s", want, vals)
		}
	}
	if strings.Contains(string(vals), "yon.localhost") {
		t.Errorf("k3s values.yaml has a Kind host:\n%s", vals)
	}
	// tests/homelab.sh: nothing staged, the service runs as written
	svc, _ := os.ReadFile(filepath.Join(dir, "service.yaml"))
	if strings.Contains(string(svc)+string(vals), "replicas:") {
		t.Errorf("k3s service is staged:\n%s\n%s", svc, vals)
	}
	p, _ := ResolvePlatform(root, "", "team-gamma")
	if tdir, err := WriteProject(root, p, "team-gamma"); err != nil || tdir != filepath.Join(root, "platforms", "team-gamma", "projects", "team-gamma") {
		t.Errorf("k3s project dir = %s, %v; want platforms/team-gamma/projects/team-gamma", tdir, err)
	}

	setTarget(t, "kind\n")
	root = t.TempDir()
	dir, err = WriteService(root, s)
	if err != nil || dir != filepath.Join(root, "platforms", "sandbox", "services", "demo") {
		t.Fatalf("kind service dir = %s, %v; want platforms/sandbox/services/demo", dir, err)
	}
	vals, _ = os.ReadFile(filepath.Join(dir, "local", "values.yaml"))
	if !strings.Contains(string(vals), "- demo.yon.localhost:8080") || strings.Contains(string(vals), "tls:") {
		t.Errorf("kind values.yaml changed:\n%s", vals)
	}
	if tdir, err := WriteProject(root, DefaultPlatform(), "team-gamma"); err != nil || tdir != filepath.Join(root, "platforms", "sandbox", "projects", "team-gamma") {
		t.Errorf("kind project dir = %s, %v; want platforms/sandbox/projects/team-gamma", tdir, err)
	}
}

// Two projects may both run a "web": images, hosts and secrets carry the project.
func TestWriteServiceProject(t *testing.T) {
	t.Setenv("YON_HOME", t.TempDir())
	root := t.TempDir()
	dir, err := WriteService(root, Service{Name: "web", Port: 8000, Tag: "abc1234", Project: "team-alpha"})
	if err != nil {
		t.Fatal(err)
	}
	if want := filepath.Join(root, "platforms/sandbox/projects/team-alpha/services/web"); dir != want {
		t.Errorf("dir %s, want %s", dir, want)
	}
	values, _ := os.ReadFile(filepath.Join(dir, "local", "values.yaml"))
	for _, want := range []string{"localhost:5001/team-alpha-web:abc1234", "team-alpha-web.yon.localhost"} {
		if !strings.Contains(string(values), want) {
			t.Errorf("missing %q in:\n%s", want, values)
		}
	}
}

// Problem: two deploys finishing together: the second push is rejected
// non-fast-forward after a full build.
// Fix: Publish rebases onto origin's branch between commit and push.
// Context: a bare repo in t.TempDir() with a competing commit.
func TestPublishRebasesBeforePush(t *testing.T) {
	for _, k := range []string{"GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"} {
		t.Setenv(k, "t")
	}
	tmp := t.TempDir()
	origin, a, b := filepath.Join(tmp, "origin"), filepath.Join(tmp, "a"), filepath.Join(tmp, "b")
	git := func(dir string, args ...string) {
		t.Helper()
		if out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
	}
	git(tmp, "init", "-q", "--bare", "-b", "main", origin)
	git(tmp, "clone", "-q", origin, a)
	write(t, a, "README", "x\n")
	git(a, "add", ".")
	git(a, "commit", "-qm", "init")
	git(a, "push", "-q", "origin", "main")
	git(tmp, "clone", "-q", origin, b)
	write(t, b, "other", "b\n")
	git(b, "add", ".")
	git(b, "commit", "-qm", "chore: deploy other")
	git(b, "push", "-q", "origin", "main")

	write(t, a, "mine", "a\n")
	if err := Publish(a, "mine", "chore: deploy mine"); err != nil {
		t.Fatal(err)
	}
	log, _ := exec.Command("git", "-C", origin, "log", "--format=%s", "main").Output()
	if got := string(log); got != "chore: deploy mine\nchore: deploy other\ninit\n" {
		t.Errorf("origin main log:\n%s", got)
	}
}

// Problem: on a server, yon add wrote Kind's <host>.yon.localhost:8080, which no
// real DNS or certificate covers. Fix: <host>.<YON_DOMAIN>, no port, TLS on
// (the chart default), signed by the issuer the server overlay passes.
func TestAddOnServerWritesDomainHost(t *testing.T) {
	if _, err := exec.LookPath("helm"); err != nil {
		t.Skip("helm not installed")
	}
	t.Setenv("YON_HOME", t.TempDir())
	setTarget(t, "server\n")
	t.Setenv("YON_PLATFORM", "acme")
	s := Service{Name: "web", Project: "shop", Port: 8000, Tag: "abc1234"}
	if _, err := WriteService(t.TempDir(), s); err == nil {
		t.Error("no YON_DOMAIN: want an error, not a Kind host")
	}
	t.Setenv("YON_DOMAIN", "acme.example")
	dir, err := WriteService(t.TempDir(), s)
	if err != nil {
		t.Fatal(err)
	}
	vals, _ := os.ReadFile(filepath.Join(dir, "local", "values.yaml"))
	if !strings.Contains(string(vals), "hosts: [shop-web.acme.example]\n") || strings.Contains(string(vals), "tls:") {
		t.Errorf("want host shop-web.acme.example with the TLS default:\n%s", vals)
	}
	out, err := exec.Command("helm", "template", "x", "../../../charts/yon-service", "--show-only", "templates/ingress.yaml",
		"-f", filepath.Join(dir, "service.yaml"), "-f", filepath.Join(dir, "local", "values.yaml")).CombinedOutput()
	if err != nil {
		t.Fatalf("helm template: %v\n%s", err, out)
	}
	for _, want := range []string{"host: shop-web.acme.example\n", "- shop-web.acme.example\n", "secretName:"} {
		if !strings.Contains(string(out), want) {
			t.Errorf("ingress missing %q:\n%s", want, out)
		}
	}
}
