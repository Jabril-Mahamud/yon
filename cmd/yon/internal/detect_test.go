package internal

import (
	"os"
	"path/filepath"
	"slices"
	"testing"
)

// Keys come from every .env.example (root, then components), once each, minus
// what YON injects: PORT always, DATABASE_URL/PG* with postgres, OIDC_* with auth.
func TestDetectSecrets(t *testing.T) {
	root := t.TempDir()
	write(t, root, ".env.example", `# comment
OPENAI_API_KEY=sk-...
export STRIPE_KEY="x"
PORT=3000
DATABASE_URL=postgres://localhost/db
not-a-key=1
  # INDENTED_COMMENT=1

`)
	for _, d := range []string{"backend", "frontend"} {
		os.Mkdir(filepath.Join(root, d), 0o755)
	}
	write(t, filepath.Join(root, "backend"), ".env.sample", "OPENAI_API_KEY=\nOIDC_ISSUER=x\nPGHOST=x\n")
	write(t, filepath.Join(root, "frontend"), ".env.example", "NEXT_PUBLIC_API_URL=/api\n")
	dirs := []string{root, filepath.Join(root, "backend"), filepath.Join(root, "frontend")}

	if got, want := DetectSecrets(dirs, true, true), []string{"OPENAI_API_KEY", "STRIPE_KEY"}; !slices.Equal(got, want) {
		t.Errorf("with postgres+auth = %v, want %v", got, want)
	}
	if got, want := DetectSecrets(dirs, false, false), []string{"OPENAI_API_KEY", "STRIPE_KEY", "DATABASE_URL", "OIDC_ISSUER", "PGHOST"}; !slices.Equal(got, want) {
		t.Errorf("without = %v, want %v", got, want)
	}
	if got := DetectSecrets([]string{t.TempDir()}, false, false); got != nil {
		t.Errorf("no .env.example = %v", got)
	}
}

func TestComposeHasPostgres(t *testing.T) {
	for body, want := range map[string]bool{
		"services:\n  db:\n    image: postgres:17\n":                          true,
		"services:\n  db:\n    image: \"postgres\"\n":                         true,
		"services:\n  db:\n    image: docker.io/library/postgres@sha256:ab\n": true,
		"services:\n  db:\n    image: postgres\n":                             true,
		"services:\n  db:\n    image: postgis/postgis:16\n":                   false,
		"services:\n  db:\n    image: postgres-exporter:1\n":                  false,
		"services:\n  db:\n    # image: postgres:17\n":                        false,
		"services:\n  cache:\n    image: redis:7\n":                           false,
	} {
		dir := t.TempDir()
		write(t, dir, "compose.yaml", body)
		if _, got := ComposeHasPostgres(dir); got != want {
			t.Errorf("%q = %v, want %v", body, got, want)
		}
	}
	dir := t.TempDir()
	write(t, dir, "docker-compose.yml", "services:\n  db:\n    image: postgres:16\n")
	if f, ok := ComposeHasPostgres(dir); !ok || f != "docker-compose.yml" {
		t.Errorf("docker-compose.yml = %q %v", f, ok)
	}
}

// No terminal (a deploy Job): keys with YON_SECRET_<KEY> are kept, the rest skipped.
func TestPromptOptionalSkipsMissing(t *testing.T) {
	t.Setenv("YON_SECRET_A", "1")
	t.Setenv("YON_SECRET_C", "")
	r, w, _ := os.Pipe()
	w.Close()
	old := os.Stdin
	os.Stdin = r
	t.Cleanup(func() { os.Stdin = old })
	kept, values, err := PromptOptional([]string{"A", "B", "C"})
	if err != nil || !slices.Equal(kept, []string{"A"}) || !slices.Equal(values, []string{"1"}) {
		t.Errorf("= %v %v %v, want [A] [1]", kept, values, err)
	}
}
