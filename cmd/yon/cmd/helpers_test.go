package cmd

import (
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// testRepo is a throwaway repo holding platforms/ on main with a bare origin, cwd'd into, so
// RepoRoot, OnMain and Publish run for real. Target is Kind (platforms/sandbox).
// Returns the checkout and a git runner.
func testRepo(t *testing.T) (root, origin string, git func(dir string, args ...string) string) {
	t.Helper()
	for _, k := range []string{"GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"} {
		t.Setenv(k, "t")
	}
	t.Setenv("YON_TARGET", "kind")
	t.Setenv("YON_HOME", t.TempDir())
	tmp := t.TempDir()
	origin, root = filepath.Join(tmp, "origin"), filepath.Join(tmp, "repo")
	git = func(dir string, args ...string) string {
		t.Helper()
		out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
		return string(out)
	}
	git(tmp, "init", "-q", "--bare", "-b", "main", origin)
	git(tmp, "clone", "-q", origin, root)
	writeFile(t, filepath.Join(root, "platforms", "README.md"), "")
	git(root, "add", ".")
	git(root, "commit", "-qm", "init")
	git(root, "push", "-q", "origin", "main")
	t.Chdir(root)
	return root, origin, git
}

func writeFile(t *testing.T, path, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

// fakeBins puts kubectl and docker stand-ins first on PATH. Each logs its argv
// to the returned file; `get` prints <dir>/<name>.out, `create` echoes stdin
// (kubectl's client-side render), apply/patch save stdin to <dir>/stdin.
func fakeBins(t *testing.T) (dir string, calls func() string) {
	t.Helper()
	dir = t.TempDir()
	log := filepath.Join(dir, "calls")
	script := `#!/bin/sh
n=$(basename "$0")
echo "$n $*" >> "` + log + `"
case " $* " in
  *" get "*) cat "` + dir + `/$n.out" 2>/dev/null ;;
  *" create "*) cat ;;
  *" apply "*|*" patch "*) cat > "` + dir + `/stdin" ;;
esac
exit 0
`
	for _, n := range []string{"kubectl", "docker"} {
		if err := os.WriteFile(filepath.Join(dir, n), []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	return dir, func() string { b, _ := os.ReadFile(log); return string(b) }
}

// stdout captures what f prints.
func stdout(t *testing.T, f func() error) (string, error) {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	old := os.Stdout
	os.Stdout = w
	ferr := f()
	os.Stdout = old
	w.Close()
	b, _ := io.ReadAll(r)
	return string(b), ferr
}

func lastSubjects(git func(string, ...string) string, origin string, n string) []string {
	return strings.Split(strings.TrimSpace(git(origin, "log", "-n", n, "--format=%s", "main")), "\n")
}

// atSite is a deploy Job on one server of business acme; every site shares the repo.
func atSite(t *testing.T, site string) {
	t.Helper()
	t.Setenv("YON_TARGET", "server")
	t.Setenv("YON_PLATFORM", "acme")
	t.Setenv("YON_DOMAIN", site+".acme.example")
	t.Setenv("YON_SITE", site)
	t.Setenv("YON_BUILDKIT", "tcp://buildkitd.yon-system:1234")
}
