package internal

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"testing"
)

// Problem: SetServiceKey, AddSecretKeys and SetImageRefs edit YAML as text
// (no YAML dependency). A reformatted file could make them write broken YAML
// or change the wrong key, and that only showed up as a broken push.
// Fix: run each editor over every service.yaml and values.yaml in the repo and
// check the result still parses and only the target changed. Parsing goes
// through yq (the tests' jq wrapper, also in CI), not a new Go dependency.
func TestYAMLEditorsOnEveryRepoFile(t *testing.T) {
	if _, err := exec.LookPath("yq"); err != nil {
		t.Skip("needs yq")
	}
	root, _ := filepath.Abs(repoRoot)
	services := glob(t, root, "platforms/*/services/*/service.yaml", "platforms/*/projects/*/services/*/service.yaml")
	for _, f := range services {
		body := read(t, f)
		before := parse(t, body)

		got := parse(t, SetServiceKey(body, "port", "4242"))
		svc(before)["port"] = 4242.0
		if !reflect.DeepEqual(got, before) {
			t.Errorf("SetServiceKey(port) on %s changed more than service.port", rel(root, f))
		}

		before = parse(t, body)
		got = parse(t, AddSecretKeys(body, []string{"ROUNDTRIP_KEY"}))
		secrets, _ := svc(before)["secrets"].([]any)
		svc(before)["secrets"] = append(secrets, "ROUNDTRIP_KEY")
		if !reflect.DeepEqual(got, before) {
			t.Errorf("AddSecretKeys on %s changed more than service.secrets", rel(root, f))
		}
	}

	// Only images yon builds: yon add and redeploy never touch upstream ones.
	refRE := regexp.MustCompile(`\bref:\s*localhost:5001/([^\s,}/:]+):[^\s,}]+`)
	values := glob(t, root, "platforms/*/services/*/*/values.yaml", "platforms/*/projects/*/services/*/*/values.yaml")
	for _, f := range values {
		body := read(t, f)
		refs := map[string]string{}
		for _, m := range refRE.FindAllStringSubmatch(body, -1) {
			refs[m[1]] = "localhost:5001/" + m[1] + ":roundtrip"
		}
		if len(refs) == 0 {
			continue
		}
		path := filepath.Join(t.TempDir(), "values.yaml")
		if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := SetImageRefs(path, refs, ""); err != nil {
			t.Errorf("SetImageRefs on %s: %v", rel(root, f), err)
			continue
		}
		got := parse(t, read(t, path))
		want := replaceRefs(parse(t, body), refs)
		if !reflect.DeepEqual(got, want) {
			t.Errorf("SetImageRefs on %s changed more than the image refs", rel(root, f))
		}
	}
	if len(services) == 0 || len(values) == 0 {
		t.Fatalf("found %d service.yaml and %d values.yaml: wrong root?", len(services), len(values))
	}
}

// replaceRefs is what SetImageRefs should do, done on parsed data: every
// string that is an image ref for one of the images becomes the new ref.
func replaceRefs(v any, refs map[string]string) any {
	switch x := v.(type) {
	case map[string]any:
		for k, e := range x {
			x[k] = replaceRefs(e, refs)
		}
	case []any:
		for i, e := range x {
			x[i] = replaceRefs(e, refs)
		}
	case string:
		for image, ref := range refs {
			if regexp.MustCompile(`^(?:\S+/)?` + regexp.QuoteMeta(image) + `:\S+$`).MatchString(x) {
				return ref
			}
		}
	}
	return v
}

func parse(t *testing.T, yaml string) map[string]any {
	t.Helper()
	cmd := exec.Command("yq", ".")
	cmd.Stdin = strings.NewReader(yaml)
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("yq: %v\n%s", err, yaml)
	}
	var v map[string]any
	if err := json.Unmarshal(out, &v); err != nil {
		t.Fatalf("yq output: %v", err)
	}
	return v
}

func svc(doc map[string]any) map[string]any {
	s, _ := doc["service"].(map[string]any)
	return s
}

func glob(t *testing.T, root string, patterns ...string) []string {
	t.Helper()
	var out []string
	for _, p := range patterns {
		m, err := filepath.Glob(filepath.Join(root, p))
		if err != nil {
			t.Fatal(err)
		}
		out = append(out, m...)
	}
	return out
}

func read(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func rel(root, path string) string {
	r, _ := filepath.Rel(root, path)
	return r
}
