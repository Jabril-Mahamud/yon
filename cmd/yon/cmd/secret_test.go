package cmd

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/Jabril-Mahamud/yon/cmd/yon/internal"
)

// editServiceYAML is the read-edit-commit-push path behind yon secret set/rm:
// a real change lands on origin's main as one commit of service.yaml only, and
// an edit that changes nothing commits nothing.
func TestEditServiceYAMLPublishesOnlyRealChanges(t *testing.T) {
	for _, k := range []string{"GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"} {
		t.Setenv(k, "t")
	}
	tmp := t.TempDir()
	origin, root := filepath.Join(tmp, "origin"), filepath.Join(tmp, "repo")
	git := func(dir string, args ...string) string {
		t.Helper()
		out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
		return string(out)
	}
	git(tmp, "init", "-q", "--bare", "-b", "main", origin)
	git(tmp, "clone", "-q", origin, root)
	ref := internal.ServiceRef{Dir: "platforms/sandbox/services/demo", Name: "demo"}
	dir := filepath.Join(root, ref.Dir)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "service.yaml"), []byte("service:\n  name: demo\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "unrelated"), []byte("x\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	git(root, "add", ".")
	git(root, "commit", "-qm", "init")
	git(root, "push", "-q", "origin", "main")

	// Dirt elsewhere in the tree must not ride along
	if err := os.WriteFile(filepath.Join(root, "unrelated"), []byte("dirty\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	addKey := func(y string) string { return internal.AddSecretKeys(y, []string{"API_KEY"}) }
	changed, err := editServiceYAML(root, ref, addKey, "feat: add API_KEY to demo")
	if err != nil || !changed {
		t.Fatalf("first edit: changed %v, err %v", changed, err)
	}
	if got := git(origin, "log", "--format=%s", "main"); got != "feat: add API_KEY to demo\ninit\n" {
		t.Errorf("origin main log:\n%s", got)
	}
	if got := git(origin, "show", "--name-only", "--format=", "main"); strings.TrimSpace(got) != ref.Dir+"/service.yaml" {
		t.Errorf("commit touched %q, want only service.yaml", got)
	}

	changed, err = editServiceYAML(root, ref, addKey, "feat: add API_KEY to demo")
	if err != nil || changed {
		t.Errorf("repeat edit: changed %v, err %v; want a no-op", changed, err)
	}
	if got := git(origin, "rev-list", "--count", "main"); strings.TrimSpace(got) != "2" {
		t.Errorf("origin main has %s commits after a no-op, want 2", got)
	}
}
