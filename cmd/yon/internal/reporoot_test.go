package internal

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

// A business repo (docs/business-template) has platforms/ but no charts/:
// yon add and yon project create must work there too. An app repo has neither.
func TestRepoRootFindsYonAndBusinessRepos(t *testing.T) {
	t.Setenv("YON_HOME", t.TempDir())
	t.Setenv("YON_TARGET", "")
	for name, marker := range map[string]string{
		"yon":      "charts/yon-service/Chart.yaml",
		"business": "platforms/acme/projects/shop/project.yaml",
		"app":      "main.go",
	} {
		dir := t.TempDir()
		if out, err := exec.Command("git", "init", "-q", dir).CombinedOutput(); err != nil {
			t.Fatalf("git init: %v\n%s", err, out)
		}
		path := filepath.Join(dir, marker)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, nil, 0o644); err != nil {
			t.Fatal(err)
		}
		t.Chdir(dir)
		root, err := RepoRoot()
		if name == "app" {
			if err == nil {
				t.Errorf("app repo: RepoRoot = %s, want an error", root)
			}
			continue
		}
		if want, _ := filepath.EvalSymlinks(dir); err != nil || root != want {
			t.Errorf("%s repo: RepoRoot = %q, %v; want %s", name, root, err, want)
		}
		// up's scripts are only in the YON repo; a server's apps never are
		if _, err := YonRoot(); (err == nil) != (name == "yon") {
			t.Errorf("%s repo: YonRoot error = %v", name, err)
		}
		t.Setenv("YON_TARGET", "server")
		if _, err := RepoRoot(); (err == nil) != (name == "business") {
			t.Errorf("%s repo on a server: RepoRoot error = %v", name, err)
		}
		t.Setenv("YON_TARGET", "")
	}
}
