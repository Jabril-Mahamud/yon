package internal

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// fakeKubectl saves apply/patch stdin; `get` prints found.
func fakeKubectl(t *testing.T, found string) (stdin, calls func() string) {
	t.Helper()
	dir := t.TempDir()
	script := "#!/bin/sh\necho \"$*\" >> " + dir + "/calls\ncase \" $* \" in *' get '*) echo '" + found + "' ;; *) cat > " + dir + "/stdin ;; esac\n"
	if err := os.WriteFile(filepath.Join(dir, "kubectl"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	read := func(f string) func() string {
		return func() string { b, _ := os.ReadFile(filepath.Join(dir, f)); return string(b) }
	}
	return read("stdin"), read("calls")
}

// A value reaches the Secret byte for byte under its own key, newlines and all,
// and nothing comes from the environment: a deploy Job's holds the push token.
func TestSetSecretsKeepsValuesWhole(t *testing.T) {
	t.Setenv("GH_TOKEN", "canary")
	want := map[string]string{"PEM": "-----BEGIN KEY-----\nabc=\n-----END KEY-----\n", "A": "x\nGH_TOKEN"}
	for _, found := range []string{"", "secret/shop-web-secrets"} {
		stdin, calls := fakeKubectl(t, found)
		if err := SetSecrets("shop-web", []string{"PEM", "A"}, []string{want["PEM"], want["A"]}); err != nil {
			t.Fatal(err)
		}
		var s struct{ Data map[string][]byte }
		if err := json.Unmarshal([]byte(stdin()), &s); err != nil {
			t.Fatal(err)
		}
		if len(s.Data) != 2 || string(s.Data["PEM"]) != want["PEM"] || string(s.Data["A"]) != want["A"] {
			t.Errorf("found=%q: data %q", found, s.Data)
		}
		// An existing Secret is patched, so the keys not passed stay
		if patched := strings.Contains(calls(), " patch "); patched != (found != "") {
			t.Errorf("found=%q: calls\n%s", found, calls())
		}
	}
}

func TestReadSourceRefusesDevicesAndHugeFiles(t *testing.T) {
	dir := t.TempDir()
	zero, big, ok := filepath.Join(dir, "zero"), filepath.Join(dir, "big"), filepath.Join(dir, "ok")
	if err := os.Symlink("/dev/zero", zero); err != nil {
		t.Fatal(err)
	}
	os.WriteFile(big, make([]byte, maxSource+1), 0o644)
	os.WriteFile(ok, []byte("EXPOSE 80"), 0o644)
	for _, p := range []string{zero, big} {
		if _, err := readSource(p); err == nil {
			t.Errorf("%s was read", p)
		}
	}
	if b, err := readSource(ok); err != nil || string(b) != "EXPOSE 80" {
		t.Errorf("ok = %q %v", b, err)
	}
}

func TestFreeID(t *testing.T) {
	root := t.TempDir()
	svc := filepath.Join(root, "platforms", "acme", "projects", "a-b", "services", "web")
	os.MkdirAll(svc, 0o755)
	os.WriteFile(filepath.Join(svc, "service.yaml"), nil, 0o644)
	// project a, service b-web
	if err := FreeID(root, "a-b-web"); err == nil {
		t.Error("an id in use was accepted")
	}
	if err := FreeID(root, "a-web"); err != nil {
		t.Error(err)
	}
}
