package internal

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The host's real target file (k3s on the homelab box) must not leak into
// tests: every test starts on Kind unless it writes its own target.
func TestMain(m *testing.M) {
	home, err := os.MkdirTemp("", "yon-home")
	if err != nil {
		panic(err)
	}
	os.Setenv("YON_HOME", home)
	code := m.Run()
	os.RemoveAll(home)
	os.Exit(code)
}

func setTarget(t *testing.T, content string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(os.Getenv("YON_HOME"), "target"), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestContext(t *testing.T) {
	t.Setenv("YON_HOME", t.TempDir())
	if got := Context(); got != "kind-yon" {
		t.Errorf("no target file: Context() = %q, want kind-yon", got)
	}
	for content, want := range map[string]string{"k3s\n": "k3s", "kind": "kind-yon", "server\n": "server"} {
		setTarget(t, content)
		if got := Context(); got != want {
			t.Errorf("target %q: Context() = %q, want %q", content, got, want)
		}
	}
}

// Problem: in a pod (yon serve, deploy Jobs) there is no kubeconfig, so
// `--context kind-yon` fails every kubectl call.
// Fix: in-cluster with no target file, Context() is "" and ctxArgs drops the
// flag: kubectl falls back to the pod's service account.
func TestContextInCluster(t *testing.T) {
	t.Setenv("YON_HOME", t.TempDir())
	t.Setenv("KUBERNETES_SERVICE_HOST", "10.96.0.1")
	if got := Context(); got != "" {
		t.Errorf("in-cluster: Context() = %q, want empty", got)
	}
	if got := ctxArgs("get", "pods"); strings.Join(got, " ") != "get pods" {
		t.Errorf("in-cluster: ctxArgs = %q, want no --context", got)
	}
	setTarget(t, "kind\n")
	if got := ctxArgs("get"); strings.Join(got, " ") != "--context kind-yon get" {
		t.Errorf("target file wins in a pod too: ctxArgs = %q", got)
	}
}

// Only the guard, never Down/Pause/Resume: a broken guard under test would run
// kind delete / docker stop against a real cluster.
func TestRefuseOnK3s(t *testing.T) {
	t.Setenv("YON_HOME", t.TempDir())
	if err := refuseOnK3s("delete"); err != nil {
		t.Errorf("kind target: refuseOnK3s = %v, want nil", err)
	}
	for _, target := range []string{"k3s\n", "server\n"} {
		setTarget(t, target)
		if err := refuseOnK3s("delete"); err == nil {
			t.Errorf("target %q: refuseOnK3s = nil, want error", target)
		}
	}
}

// A server syncs one business's platform (clusters/server/addons), so
// yon writes there or nowhere: never sandbox or a homelab platform.
func TestServerPlatform(t *testing.T) {
	t.Setenv("YON_HOME", t.TempDir())
	setTarget(t, "server\n")
	if _, err := ResolvePlatform(t.TempDir(), "", "shop"); err == nil {
		t.Error("no YON_PLATFORM: ResolvePlatform = nil error, want one")
	}
	t.Setenv("YON_PLATFORM", "acme")
	if got := RepoDir("services", "web"); got != filepath.Join("platforms", "acme", "services", "web") {
		t.Errorf("RepoDir = %q, want platforms/acme/services/web", got)
	}
	if p, err := ResolvePlatform(t.TempDir(), "", "shop"); err != nil || p != "acme" {
		t.Errorf("ResolvePlatform = %q, %v; want acme", p, err)
	}
	if _, err := ResolvePlatform(t.TempDir(), "media", "shop"); err == nil {
		t.Error("--platform media on a server: want an error")
	}
	root := t.TempDir()
	for _, p := range []string{"acme", "media"} {
		dir := filepath.Join(root, "platforms", p, "projects", "shop")
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "project.yaml"), nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if got := ProjectFiles(root); len(got) != 1 || !strings.HasPrefix(got[0], filepath.Join("platforms", "acme")) {
		t.Errorf("ProjectFiles = %v, want acme's only", got)
	}
}

func TestSetTarget(t *testing.T) {
	t.Setenv("YON_HOME", t.TempDir())
	if err := SetTarget("eks"); err == nil {
		t.Error("SetTarget(eks) = nil, want error")
	}
	if _, err := os.Stat(filepath.Join(os.Getenv("YON_HOME"), "target")); !os.IsNotExist(err) {
		t.Error("rejected target still wrote the file")
	}
	for _, target := range []string{"k3s", "kind", "server"} {
		if err := SetTarget(target); err != nil {
			t.Fatalf("SetTarget(%q) = %v", target, err)
		}
		if got := Target(); got != target {
			t.Errorf("after SetTarget(%q): Target() = %q", target, got)
		}
	}
}

// Problem: a deploy Job on k3s has no target file, so yon add wrote
// services/<name> (Kind's) and the homelab never deployed it.
// Fix: YON_TARGET (set by yon serve on the Job) wins over the file, and a
// pod still drops --context: kubectl uses the service account.
func TestTargetFromEnv(t *testing.T) {
	t.Setenv("YON_HOME", t.TempDir())
	setTarget(t, "kind\n")
	t.Setenv("YON_TARGET", "k3s")
	if got := Target(); got != "k3s" {
		t.Errorf("Target() = %q, want k3s from YON_TARGET", got)
	}
	if got := RepoDir("services", "web"); got != filepath.Join("platforms", "yon", "services", "web") {
		t.Errorf("RepoDir = %q, want platforms/yon/services/web", got)
	}

	t.Setenv("YON_HOME", t.TempDir())
	t.Setenv("KUBERNETES_SERVICE_HOST", "10.43.0.1")
	if got := Context(); got != "" {
		t.Errorf("in a pod with YON_TARGET=k3s: Context() = %q, want empty", got)
	}
}
