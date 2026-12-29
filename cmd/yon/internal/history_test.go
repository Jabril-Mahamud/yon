package internal

import (
	"os"
	"path/filepath"
	"testing"
)

func TestParseImagesSkipsUpstream(t *testing.T) {
	got := ParseImages(mustString(t, "testdata/platforms/sandbox/services/demo/local/values.yaml"))
	if len(got) != 2 || got["demo-backend"] == "" || got["demo-frontend"] == "" {
		t.Errorf("want demo-backend + demo-frontend only, got %v", got)
	}
}

func TestParseImagesFlowStyle(t *testing.T) {
	got := ParseImages("image: &ingest { ref: localhost:5001/shop-ingest:c9de198 }\n")
	if got["shop-ingest"] != "c9de198" {
		t.Errorf("got %v", got)
	}
}

// A throwaway repo with three deploys and a host-only edit in between.
func TestHistoryFromGitLog(t *testing.T) {
	root := t.TempDir()
	git := func(args ...string) {
		t.Helper()
		if err := RunIn(root, "git", append([]string{"-c", "user.name=t", "-c", "user.email=t@t"}, args...)...); err != nil {
			t.Fatal(err)
		}
	}
	values := filepath.Join(root, "services", "web", "local", "values.yaml")
	os.MkdirAll(filepath.Dir(values), 0o755)
	write := func(tag, host, msg string) {
		os.WriteFile(values, []byte("service:\n  hosts: ["+host+"]\n  image:\n    ref: "+ImageRef("web", tag)+"\n"), 0o644)
		git("add", ".")
		git("commit", "-qm", msg)
	}
	git("init", "-q")
	write("aaa", "a", "feat: add web")
	write("bbb", "a", "chore: deploy web bbb")
	write("bbb", "b", "chore: move web host")
	write("ccc", "b", "chore: deploy web ccc")

	rs, err := History(root, "services/web")
	if err != nil {
		t.Fatal(err)
	}
	if len(rs) != 3 || rs[0].Tag() != "ccc" || rs[1].Tag() != "bbb" || rs[2].Tag() != "aaa" {
		t.Fatalf("want ccc, bbb, aaa; got %+v", rs)
	}
	// The host edit isn't a release; bbb dates from its deploy commit.
	if rs[1].Subject != "chore: deploy web bbb" {
		t.Errorf("bbb should be its first commit, got %q", rs[1].Subject)
	}
	prev, err := Previous(rs)
	if err != nil || prev.Tag() != "bbb" {
		t.Errorf("rollback target: %+v %v", prev, err)
	}
}

func mustString(t *testing.T, path string) string { return string(mustRead(t, path)) }
