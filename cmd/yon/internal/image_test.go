package internal

import (
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"testing"
)

func TestImageRef(t *testing.T) {
	if got := ImageRef("hello", "abc1234"); got != "localhost:5001/hello:abc1234" {
		t.Errorf("ImageRef = %q", got)
	}
}

func gitRepo(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	write(t, dir, "app.py", "print(1)\n")
	for _, args := range [][]string{
		{"init", "-q"}, {"add", "."},
		{"-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "init"},
	} {
		if out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
	}
	return dir
}

func TestImageTagCleanRepoIsSha(t *testing.T) {
	dir := gitRepo(t)
	sha, _ := Output("git", "-C", dir, "rev-parse", "--short", "HEAD")
	if got := ImageTag(dir); got != sha {
		t.Errorf("ImageTag = %q, want %q", got, sha)
	}
}

// Same sha with different content would reuse a tag: dirty trees get a timestamp.
func TestImageTagDirtyRepoIsUnique(t *testing.T) {
	dir := gitRepo(t)
	write(t, dir, "app.py", "print(2)\n")
	sha, _ := Output("git", "-C", dir, "rev-parse", "--short", "HEAD")
	if got := ImageTag(dir); !regexp.MustCompile(`^` + sha + `-\d{14}$`).MatchString(got) {
		t.Errorf("ImageTag = %q, want %s-<timestamp>", got, sha)
	}
}

// YON deploys itself: its deploy commits a new tag into the same repo. With an
// allowlist .dockerignore the tag is the last commit to the build inputs, so
// that commit (outside them) doesn't look like a new source and rebuild forever.
func TestImageTagFollowsDockerignoreAllowlist(t *testing.T) {
	dir := gitRepo(t)
	write(t, dir, ".dockerignore", "# build inputs\n*\n!app.py\n!cmd/\ncmd/dist/\n")
	commit := func(msg string) {
		t.Helper()
		for _, args := range [][]string{{"add", "."}, {"-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", msg}} {
			if out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput(); err != nil {
				t.Fatalf("git %v: %v\n%s", args, err, out)
			}
		}
	}
	commit("dockerignore")
	write(t, dir, "app.py", "print(2)\n")
	commit("input")
	input, _ := Output("git", "-C", dir, "rev-parse", "--short", "HEAD")
	if err := os.MkdirAll(filepath.Join(dir, "platforms", "svc"), 0o755); err != nil {
		t.Fatal(err)
	}
	write(t, dir, "platforms/svc/values.yaml", "ref: x\n")
	commit("deploy pin")
	if got := ImageTag(dir); got != input {
		t.Errorf("ImageTag = %q, want %q (the last commit to the build inputs)", got, input)
	}
}

func TestImageTagWithoutGit(t *testing.T) {
	if got := ImageTag(t.TempDir()); !regexp.MustCompile(`^build-\d{14}$`).MatchString(got) {
		t.Errorf("ImageTag = %q, want build-<timestamp>", got)
	}
}

func TestSetImageRefs(t *testing.T) {
	path := filepath.Join(t.TempDir(), "values.yaml")
	before := `service:
  deployment:
    containers:
      backend:
        image:
          ref: demo-backend:local
        env:
          - name: KEEP
            value: me
      frontend:
        image:
          ref: localhost:5001/demo-frontend:old
`
	write(t, filepath.Dir(path), "values.yaml", before)
	changed, err := SetImageRefs(path, map[string]string{
		"demo-backend":  "localhost:5001/demo-backend:new",
		"demo-frontend": "localhost:5001/demo-frontend:new",
	}, "")
	if err != nil || !changed {
		t.Fatalf("SetImageRefs = %v, %v", changed, err)
	}
	got, _ := os.ReadFile(path)
	want := regexp.MustCompile(`ref: localhost:5001/demo-backend:new\n        env:\n          - name: KEEP\n            value: me\n[\s\S]*ref: localhost:5001/demo-frontend:new\n$`)
	if !want.Match(got) {
		t.Errorf("values.yaml:\n%s", got)
	}
}

func TestSetImageRefsUnchanged(t *testing.T) {
	path := filepath.Join(t.TempDir(), "values.yaml")
	write(t, filepath.Dir(path), "values.yaml", "ref: localhost:5001/hello:abc\n")
	if changed, err := SetImageRefs(path, map[string]string{"hello": "localhost:5001/hello:abc"}, ""); changed || err != nil {
		t.Errorf("SetImageRefs = %v, %v; want no change", changed, err)
	}
}

// "demo" must not rewrite "demo-backend", or a monorepo's refs cross.
func TestSetImageRefsMatchesWholeName(t *testing.T) {
	path := filepath.Join(t.TempDir(), "values.yaml")
	write(t, filepath.Dir(path), "values.yaml", "ref: demo-backend:local\n")
	if _, err := SetImageRefs(path, map[string]string{"demo": "localhost:5001/demo:x"}, ""); err == nil {
		t.Error("want error: no ref for image demo")
	}
}

// Homelab values use flow style; the tag ends at "}", not end of line.
func TestSetImageRefsFlowStyle(t *testing.T) {
	path := filepath.Join(t.TempDir(), "values.yaml")
	write(t, filepath.Dir(path), "values.yaml", "image: &ingest { ref: localhost:5001/shop-ingest:old }\n")
	if changed, err := SetImageRefs(path, map[string]string{"shop-ingest": "localhost:5001/shop-ingest:new"}, ""); !changed || err != nil {
		t.Fatalf("SetImageRefs = %v, %v", changed, err)
	}
	if got, _ := os.ReadFile(path); string(got) != "image: &ingest { ref: localhost:5001/shop-ingest:new }\n" {
		t.Errorf("got %q", got)
	}
}

// A service added before it moved into a project has unprefixed refs; a rerun
// with --project renames them to the project-prefixed image in place.
// yon-ui writes its sha once: `ref: &yon <image>`, with YON_IMAGE: *yon. The
// anchor stays, only the image moves.
func TestSetImageRefsKeepsAnchor(t *testing.T) {
	path := filepath.Join(t.TempDir(), "values.yaml")
	write(t, filepath.Dir(path), "values.yaml", "image:\n  ref: &yon localhost:5001/yon-ui:old\nenv:\n  - value: *yon\n")
	if changed, err := SetImageRefs(path, map[string]string{"yon-ui": "localhost:5001/yon-ui:new"}, ""); !changed || err != nil {
		t.Fatalf("SetImageRefs = %v, %v", changed, err)
	}
	if got, _ := os.ReadFile(path); string(got) != "image:\n  ref: &yon localhost:5001/yon-ui:new\nenv:\n  - value: *yon\n" {
		t.Errorf("got %q", got)
	}
}

func TestSetImageRefsRenamesLegacy(t *testing.T) {
	path := filepath.Join(t.TempDir(), "values.yaml")
	write(t, filepath.Dir(path), "values.yaml", "ref: localhost:5001/journalist-backend:old\nref: localhost:5001/journalist-frontend:old\n")
	changed, err := SetImageRefs(path, map[string]string{
		"journalist-journalist-backend":  "localhost:5001/journalist-journalist-backend:new",
		"journalist-journalist-frontend": "localhost:5001/journalist-journalist-frontend:new",
	}, "journalist-")
	if !changed || err != nil {
		t.Fatalf("SetImageRefs = %v, %v", changed, err)
	}
	want := "ref: localhost:5001/journalist-journalist-backend:new\nref: localhost:5001/journalist-journalist-frontend:new\n"
	if got, _ := os.ReadFile(path); string(got) != want {
		t.Errorf("got %q", got)
	}
}

// fakeRun records argv instead of running builds.
func fakeRun(t *testing.T) *[][]string {
	t.Helper()
	calls := &[][]string{}
	old := run
	run = func(name string, args ...string) error {
		*calls = append(*calls, append([]string{name}, args...))
		return nil
	}
	t.Cleanup(func() { run = old })
	return calls
}

func hasCall(calls [][]string, want ...string) bool {
	for _, c := range calls {
		if slices.Equal(c, want) {
			return true
		}
	}
	return false
}

// Problem: in a pod there's no Docker daemon; `docker build --load` + `docker push` fail.
// Fix: with YON_BUILDKIT set, Dockerfile and Railpack paths both build through
// the remote `yon` builder with --push to the push registry, never `docker push`.
// Unset, argv is unchanged.
// Context: argv captured via the run seam; no real build.
func TestBuildUsesRemoteBuilderWhenSet(t *testing.T) {
	bin := t.TempDir()
	write(t, bin, "railpack", "#!/bin/sh\n")
	os.Chmod(filepath.Join(bin, "railpack"), 0o755)
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	dockerfile := t.TempDir()
	write(t, dockerfile, "Dockerfile", "FROM scratch\n")
	railpack := t.TempDir()

	t.Run("unset", func(t *testing.T) {
		calls := fakeRun(t)
		if err := BuildAndPush("localhost:5001/web:abc", dockerfile, []string{"K=V"}); err != nil {
			t.Fatal(err)
		}
		if !hasCall(*calls, "docker", "build", "-t", "localhost:5001/web:abc", "--build-arg", "K=V", dockerfile) ||
			!hasCall(*calls, "docker", "push", "localhost:5001/web:abc") {
			t.Errorf("calls %q", *calls)
		}
	})

	t.Setenv("YON_BUILDKIT", "tcp://buildkitd.yon-system:1234")
	t.Setenv("YON_PUSH_REGISTRY", "yon-registry:5000")
	for _, tc := range []struct {
		dir  string
		want []string
	}{
		{dockerfile, []string{"docker", "buildx", "build", "--builder", "yon", "--push", "-t", "yon-registry:5000/web:abc", "--build-arg", "K=V", dockerfile}},
		{railpack, nil},
	} {
		calls := fakeRun(t)
		var args []string
		if tc.dir == dockerfile {
			args = []string{"K=V"}
		}
		if err := BuildAndPush("localhost:5001/web:abc", tc.dir, args); err != nil {
			t.Fatal(err)
		}
		var build []string
		for _, c := range *calls {
			if len(c) > 1 && c[0] == "docker" && c[1] == "push" {
				t.Errorf("docker push with a remote builder: %q", c)
			}
			if len(c) > 2 && c[1] == "buildx" && c[2] == "build" {
				build = c
			}
		}
		if tc.want != nil && !slices.Equal(build, tc.want) {
			t.Errorf("build argv %q, want %q", build, tc.want)
		}
		if !slices.Contains(build, "--push") || !slices.Contains(build, "yon-registry:5000/web:abc") || slices.Contains(build, "--load") {
			t.Errorf("%s: build argv %q", tc.dir, build)
		}
	}
}

// Problem: pushing to yon-registry:5000 and writing that name into
// values.yaml breaks pulls: nodes only know localhost:5001.
// Fix: refs stay localhost:5001/<name>:<tag> whatever YON_PUSH_REGISTRY says.
func TestImageRefKeepsNodeRegistry(t *testing.T) {
	t.Setenv("YON_PUSH_REGISTRY", "yon-registry:5000")
	if got := ImageRef("web", "abc"); got != "localhost:5001/web:abc" {
		t.Errorf("ImageRef = %q", got)
	}
	if got := pushRef("localhost:5001/web:abc"); got != "yon-registry:5000/web:abc" {
		t.Errorf("pushRef = %q", got)
	}
}

// The release CronJob reruns yon add every few minutes: it must see "already
// deployed" without a build. A longer tag sharing the prefix doesn't count.
func TestHasImageRefs(t *testing.T) {
	dir := t.TempDir()
	write(t, dir, "values.yaml", "image:\n  ref: &yon localhost:5001/yon-ui:abc1234\nother: { ref: localhost:5001/x:def5678-20261214000000 }\n")
	path := filepath.Join(dir, "values.yaml")
	for _, c := range []struct {
		refs map[string]string
		want bool
	}{
		{map[string]string{"yon-ui": "localhost:5001/yon-ui:abc1234"}, true},
		{map[string]string{"yon-ui": "localhost:5001/yon-ui:abc1234", "x": "localhost:5001/x:def5678-20261214000000"}, true},
		{map[string]string{"yon-ui": "localhost:5001/yon-ui:abc9999"}, false},
		{map[string]string{"x": "localhost:5001/x:def5678"}, false},
	} {
		if got, err := HasImageRefs(path, c.refs); err != nil || got != c.want {
			t.Errorf("HasImageRefs(%v) = %v, %v; want %v", c.refs, got, err, c.want)
		}
	}
}

// Problem: anyone who reaches buildkitd can push any image, so it asks clients
// for a certificate; without it the builder can't connect.
// Fix: YON_BUILDKIT_TLS adds the mounted files to the builder. Unset (k3s's
// loopback buildkitd), none.
func TestBuilderClientCertificate(t *testing.T) {
	t.Setenv("PATH", t.TempDir()) // no docker: the builder doesn't exist yet
	t.Setenv("YON_BUILDKIT", "tcp://b:1234")
	for dir, want := range map[string][]string{
		"":     {"docker", "buildx", "create", "--name", "yon", "--driver", "remote", "tcp://b:1234"},
		"/tls": {"docker", "buildx", "create", "--name", "yon", "--driver", "remote", "--driver-opt", "cacert=/tls/ca.crt,cert=/tls/tls.crt,key=/tls/tls.key", "tcp://b:1234"},
	} {
		t.Setenv("YON_BUILDKIT_TLS", dir)
		calls := fakeRun(t)
		if _, err := builder(); err != nil || !hasCall(*calls, want...) {
			t.Errorf("tls %q: calls %q, err %v", dir, *calls, err)
		}
	}
}

// Problem: on a server the push port only takes buildkitd's certificate, so a
// deploy Job can't ask it whether a tag exists.
// Fix: reads go to YON_PULL_REGISTRY when set.
func TestPullHost(t *testing.T) {
	t.Setenv("YON_PUSH_REGISTRY", "yon-registry:5001")
	if got := pullHost(); got != "yon-registry:5001" {
		t.Errorf("pullHost = %q", got)
	}
	t.Setenv("YON_PULL_REGISTRY", "yon-registry:5000")
	if got := pullHost(); got != "yon-registry:5000" {
		t.Errorf("pullHost = %q", got)
	}
}
