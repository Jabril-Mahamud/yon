package internal

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sort"
	"strings"
)

// ServiceRef locates a service: its dir (service.yaml lists secret keys, <site>/
// values.yaml holds image refs) and its id (the yon-secrets source Secret).
type ServiceRef struct {
	Dir     string // repo-relative service dir
	ID      string // yon.id: <project>-<svc> or <svc>; the source Secret is <ID>-secrets
	Name    string
	Project string
}

// LocateService finds a service's dir in the repo; project services sit under
// their project and get a project-prefixed id (v2 gotcha 3). The target's
// platform wins, but any other is found too, so `yon render demo` works with
// k3s targeted. A service only other sites run is an error.
func LocateService(root, name, project string) (ServiceRef, error) {
	ref := ServiceRef{ID: name, Name: name, Project: project}
	rel := filepath.Join("services", name)
	if project != "" {
		ref.ID = project + "-" + name
		rel = filepath.Join("projects", project, "services", name)
	}
	others, _ := filepath.Glob(filepath.Join(root, "platforms", "*", rel))
	var elsewhere []string
	for _, dir := range append([]string{filepath.Join(root, RepoDir("", rel))}, others...) {
		if _, err := os.Stat(filepath.Join(dir, "service.yaml")); err == nil {
			if Elsewhere(dir) {
				elsewhere = OtherSites(dir)
				continue
			}
			ref.Dir, _ = filepath.Rel(root, dir)
			return ref, nil
		}
	}
	if elsewhere != nil {
		return ServiceRef{}, fmt.Errorf("%s isn't at site %s, only at %s", rel, Site(), strings.Join(elsewhere, ", "))
	}
	return ServiceRef{}, fmt.Errorf("no service %s (project service? pass --project)", rel)
}

// PromptSecrets reads each value from YON_SECRET_<KEY>, else the terminal
// with echo off. No env and no terminal is an error, not a hang: deploy Jobs
// have no TTY.
func PromptSecrets(keys []string) ([]string, error) {
	in := bufio.NewReader(os.Stdin)
	values := make([]string, len(keys))
	for i, k := range keys {
		if v, ok := os.LookupEnv("YON_SECRET_" + k); ok {
			values[i] = v
			continue
		}
		if !isTerminal(os.Stdin) {
			return nil, fmt.Errorf("no value for %s: set YON_SECRET_%s or run in a terminal", k, k)
		}
		v, err := readHidden(in, k)
		if err != nil {
			return nil, err
		}
		values[i] = v
	}
	return values, nil
}

func isTerminal(f *os.File) bool {
	fi, err := f.Stat()
	return err == nil && fi.Mode()&os.ModeCharDevice != 0
}

// readHidden turns echo off with stty rather than pulling in x/term for it.
func readHidden(in *bufio.Reader, key string) (string, error) {
	fmt.Fprintf(os.Stderr, "%s: ", key)
	stty := func(arg string) {
		c := exec.Command("stty", arg)
		c.Stdin = os.Stdin
		_ = c.Run()
	}
	stty("-echo")
	defer func() { stty("echo"); fmt.Fprintln(os.Stderr) }()
	line, err := in.ReadString('\n')
	if err != nil && err != io.EOF {
		return "", fmt.Errorf("reading %s: %w", key, err)
	}
	return strings.TrimRight(line, "\r\n"), nil
}

// SetSecrets writes keys to the source Secret and keeps the ones not passed
// this time (another --secret, app-clients.sh's OIDC_CLIENT_SECRET).
func SetSecrets(id string, keys, values []string) error {
	found, err := KubectlOutput("-n", "yon-secrets", "get", "secret", id+"-secrets", "--ignore-not-found", "-o", "name")
	if err != nil {
		return err
	}
	data := map[string][]byte{}
	for i, k := range keys {
		data[k] = []byte(values[i])
	}
	if found == "" {
		return createSecret(id, data)
	}
	patch, err := json.Marshal(map[string]any{"data": data})
	if err != nil {
		return err
	}
	return patchSecret(id, "merge", patch)
}

// UnsetSecret drops one key from the source Secret, if it's there.
func UnsetSecret(id, key string) error {
	keys, err := SecretKeys(id)
	if err != nil || !slices.Contains(keys, key) {
		return err
	}
	patch, _ := json.Marshal([]map[string]string{{"op": "remove", "path": "/data/" + key}})
	return patchSecret(id, "json", patch)
}

// Patches go in on stdin, so values never show in ps.
func patchSecret(id, kind string, patch []byte) error {
	c := exec.Command("kubectl", ctxArgs("-n", "yon-secrets", "patch", "secret",
		id+"-secrets", "--type", kind, "--patch-file", "/dev/stdin")...)
	c.Stdin, c.Stdout, c.Stderr = strings.NewReader(string(patch)), os.Stdout, os.Stderr
	if err := c.Run(); err != nil {
		return fmt.Errorf("patch secret %s-secrets: %w", id, err)
	}
	return nil
}

// SecretKeys lists key names in the source Secret. Never values.
func SecretKeys(id string) ([]string, error) {
	out, err := KubectlOutput("-n", "yon-secrets", "get", "secret", id+"-secrets", "--ignore-not-found", "-o", "json")
	if err != nil || out == "" {
		return nil, err
	}
	var s struct{ Data map[string]string }
	if err := json.Unmarshal([]byte(out), &s); err != nil {
		return nil, err
	}
	keys := make([]string, 0, len(s.Data))
	for k := range s.Data {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys, nil
}
