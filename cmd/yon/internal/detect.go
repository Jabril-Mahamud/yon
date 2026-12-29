package internal

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

// envExamples are where repos list the env vars they need, without values.
var envExamples = []string{".env.example", ".env.sample"}

// maxSource is far above any real Dockerfile, compose file or .env.example.
const maxSource = 1 << 20

// readSource reads a file of the repo being deployed. That repo isn't trusted:
// a link to /dev/zero, or a huge file, must not eat the server's memory.
func readSource(path string) ([]byte, error) {
	fi, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if !fi.Mode().IsRegular() || fi.Size() > maxSource {
		return nil, fmt.Errorf("%s: not a regular file under 1 MiB", path)
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return io.ReadAll(io.LimitReader(f, maxSource)) // /proc files say size 0
}

// DetectSecrets lists the keys a repo's .env.example files declare, in each of
// dirs (the repo root, then its components), minus what YON injects itself.
// NEXT_PUBLIC_* are skipped: they're baked in at build time (--build-arg).
func DetectSecrets(dirs []string, postgres, auth bool) []string {
	provided := func(k string) bool {
		switch {
		case k == "PORT", strings.HasPrefix(k, "NEXT_PUBLIC_"):
			return true
		case postgres && (k == "DATABASE_URL" || strings.HasPrefix(k, "PG")):
			return true
		case auth && strings.HasPrefix(k, "OIDC_"):
			return true
		}
		return false
	}
	var keys []string
	for _, d := range dirs {
		for _, name := range envExamples {
			for _, k := range envKeys(filepath.Join(d, name)) {
				if !provided(k) && !slices.Contains(keys, k) {
					keys = append(keys, k)
				}
			}
		}
	}
	return keys
}

// envKeys reads KEY=... lines; comments, blanks and invalid names are skipped.
func envKeys(path string) []string {
	body, err := readSource(path)
	if err != nil {
		return nil
	}
	var keys []string
	sc := bufio.NewScanner(bytes.NewReader(body))
	for sc.Scan() {
		line := strings.TrimPrefix(strings.TrimSpace(sc.Text()), "export ")
		k, _, ok := strings.Cut(line, "=")
		if k = strings.TrimSpace(k); ok && !strings.HasPrefix(k, "#") && ValidSecretKey(k) {
			keys = append(keys, k)
		}
	}
	return keys
}

var composeFiles = []string{"compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml"}

// A compose service on the official postgres image. Not postgis or pgvector:
// YON's Postgres has neither extension, so those still need --postgres by hand.
var postgresImage = regexp.MustCompile(`(?m)^\s*image:\s*["']?(?:docker\.io/)?(?:library/)?postgres(?:[:@"'\s]|$)`)

// ComposeHasPostgres: the repo's compose file runs Postgres, so it wants a database.
// shortcut: a line scan, not a YAML parse (no YAML dependency), so any
// `image: postgres` line counts, whatever key it sits under. Parse properly if
// that ever misfires.
func ComposeHasPostgres(dir string) (string, bool) {
	for _, name := range composeFiles {
		if b, err := readSource(filepath.Join(dir, name)); err == nil && postgresImage.Match(b) {
			return name, true
		}
	}
	return "", false
}

// PromptOptional is PromptSecrets for detected keys: an empty answer, or no
// terminal and no YON_SECRET_<KEY> (a deploy Job), skips the key instead of
// failing, so a repo's .env.example never blocks a deploy that worked without it.
func PromptOptional(keys []string) (kept, values []string, err error) {
	in := bufio.NewReader(os.Stdin)
	for _, k := range keys {
		v, ok := os.LookupEnv("YON_SECRET_" + k)
		if !ok && isTerminal(os.Stdin) {
			if v, err = readHidden(in, k+" (Enter skips)"); err != nil {
				return nil, nil, err
			}
		}
		if v == "" {
			fmt.Fprintf(os.Stderr, "skipping %s: no value\n", k)
			continue
		}
		kept, values = append(kept, k), append(values, v)
	}
	return kept, values, nil
}

// Needs is what `yon add` would detect in a repo: the deploy form asks for it up front.
type Needs struct {
	Postgres     bool     `json:"postgres"`
	PostgresFrom string   `json:"postgresFrom,omitempty"` // the compose file that runs it
	Secrets      []string `json:"secrets"`
}

// RepoNeeds runs yon add's detection (detect in cmd/add.go) on a cloned repo.
// The form has no auth option, so OIDC_* keys count as the user's.
func RepoNeeds(dir string) Needs {
	from, pg := ComposeHasPostgres(dir)
	dirs := []string{dir}
	if cs, err := FindComponents(dir); err == nil {
		for _, c := range cs {
			dirs = append(dirs, c.Dir)
		}
	}
	keys := DetectSecrets(dirs, pg, false)
	if keys == nil {
		keys = []string{} // the form reads a list, never null
	}
	return Needs{Postgres: pg, PostgresFrom: from, Secrets: keys}
}
