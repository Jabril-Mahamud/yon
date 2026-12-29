package internal

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
)

// ConfigKeys are the settings `yon config` manages, one file each under
// $YON_HOME so scripts/kind-up.sh can read target the same way.
var ConfigKeys = []string{"target", "project"}

// Config reads a setting; missing means unset.
func Config(key string) string {
	b, _ := os.ReadFile(filepath.Join(Home(), key))
	return strings.TrimSpace(string(b))
}

// Project resolves the project scope: flag, then YON_PROJECT, then `yon config set project`.
func Project(flag string) string {
	if flag != "" {
		return flag
	}
	if t := os.Getenv("YON_PROJECT"); t != "" {
		return t
	}
	return Config("project")
}

// FindService picks one service by name, scoped to a project when given (the
// CLI's --project is the project's name). Two projects may both run a "web",
// so an unscoped clash is an error, not a guess.
func FindService(st Status, name, project string) (ServiceView, error) {
	var hits []ServiceView
	for _, s := range st.Services {
		if s.Name == name && (project == "" || s.Project == project) {
			hits = append(hits, s)
		}
	}
	switch len(hits) {
	case 1:
		return hits[0], nil
	case 0:
		return ServiceView{}, fmt.Errorf("no service %q (see `yon status`)", name)
	}
	keys := make([]string, len(hits))
	for i, h := range hits {
		keys[i] = h.Key()
	}
	return ServiceView{}, fmt.Errorf("%q is in several projects (%s): pass --project", name, strings.Join(keys, ", "))
}

// SetConfig validates and writes a setting; an empty value unsets it.
func SetConfig(key, value string) error {
	path := filepath.Join(Home(), key)
	switch {
	case !slices.Contains(ConfigKeys, key):
		return fmt.Errorf("unknown key %q (%s)", key, strings.Join(ConfigKeys, ", "))
	case value == "":
		if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
			return err
		}
		return nil
	case key == "target":
		return SetTarget(value)
	case !ValidName(value):
		return fmt.Errorf("%q isn't a valid %s name", value, key)
	}
	if err := os.MkdirAll(Home(), 0o755); err != nil {
		return err
	}
	return os.WriteFile(path, []byte(value+"\n"), 0o644)
}
