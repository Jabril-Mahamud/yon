package internal

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// k3s: the flag wins, else the platform already holding the project, else a
// platform of its own (one product, one business). No project: YON's own.
func TestResolvePlatformK3s(t *testing.T) {
	t.Setenv("YON_HOME", t.TempDir())
	setTarget(t, "k3s\n")
	root := t.TempDir()
	if _, err := WriteProject(root, "journalist", "journalist"); err != nil {
		t.Fatal(err)
	}
	cases := []struct{ flag, project, want string }{
		{"cv", "", "cv"},
		{"", "journalist", "journalist"},
		{"", "media", "media"},
		{"", "", "yon"},
	}
	for _, c := range cases {
		if got, err := ResolvePlatform(root, c.flag, c.project); err != nil || got != c.want {
			t.Errorf("ResolvePlatform(%q, %q) = %q, %v; want %q", c.flag, c.project, got, err, c.want)
		}
	}
	// k3s never syncs sandbox, and a platform name becomes a path segment
	for _, bad := range []string{"sandbox", "Bad_Name", "../x"} {
		if _, err := ResolvePlatform(root, bad, ""); err == nil {
			t.Errorf("ResolvePlatform(%q) on k3s: want error", bad)
		}
	}
}

// Kind syncs platforms/sandbox only: any other platform would never deploy.
func TestResolvePlatformKind(t *testing.T) {
	t.Setenv("YON_HOME", t.TempDir())
	setTarget(t, "kind\n")
	if got, err := ResolvePlatform(t.TempDir(), "", "team-alpha"); err != nil || got != "sandbox" {
		t.Errorf("kind default = %q, %v; want sandbox", got, err)
	}
	if _, err := ResolvePlatform(t.TempDir(), "journalist", ""); err == nil {
		t.Error("kind with --platform journalist: want error")
	}
}

// One project in two platforms would be two apps fighting over one namespace.
func TestResolvePlatformAmbiguous(t *testing.T) {
	t.Setenv("YON_HOME", t.TempDir())
	setTarget(t, "k3s\n")
	root := t.TempDir()
	// By hand: WriteProject refuses the duplicate, but a hand-made one can still land.
	for _, p := range []string{"media", "journalist"} {
		dir := filepath.Join(root, PlatformDir(p, "projects", "journalist"))
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "project.yaml"), nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := ResolvePlatform(root, "", "journalist"); err == nil {
		t.Error("project in two platforms: want error")
	}
}

// A standalone platform: its own dir, and a service named after its project
// gets the plain host, not journalist-journalist.home. Images keep the full id.
func TestWriteServiceStandalonePlatform(t *testing.T) {
	t.Setenv("YON_HOME", t.TempDir())
	setTarget(t, "k3s\n")
	root := t.TempDir()
	s := Service{Name: "journalist", Tag: "abc1234", Project: "journalist", Platform: "journalist",
		Components: []Component{{Name: "backend", Port: 8001, Path: "/api"}, {Name: "frontend", Port: 3001, Path: "/"}}}
	dir, err := WriteService(root, s)
	if err != nil {
		t.Fatal(err)
	}
	if want := filepath.Join(root, "platforms/journalist/projects/journalist/services/journalist"); dir != want {
		t.Errorf("dir %s, want %s", dir, want)
	}
	vals, _ := os.ReadFile(filepath.Join(dir, "local", "values.yaml"))
	for _, want := range []string{"hosts: [journalist.home]", "localhost:5001/journalist-journalist-backend:abc1234"} {
		if !strings.Contains(string(vals), want) {
			t.Errorf("missing %q in:\n%s", want, vals)
		}
	}
}

func TestHost(t *testing.T) {
	cases := []struct {
		s    Service
		want string
	}{
		{Service{Name: "demo"}, "demo"},
		{Service{Name: "web", Project: "team-alpha"}, "team-alpha-web"},
		{Service{Name: "journalist", Project: "journalist"}, "journalist"},
	}
	for _, c := range cases {
		if got := c.s.Host(); got != c.want {
			t.Errorf("%+v.Host() = %q; want %q", c.s, got, c.want)
		}
	}
}
