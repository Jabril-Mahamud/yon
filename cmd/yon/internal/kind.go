package internal

import (
	"cmp"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const Cluster = "yon"

// Target is the cluster YON drives: "k3s" (the host's), "server" (one business's
// Ubuntu machine, own or rented, clusters/server.yaml) or Kind (anything else).
// YON_TARGET first: a deploy Job has no target file, yon serve sets it.
func Target() string {
	if t := os.Getenv("YON_TARGET"); t != "" {
		return t
	}
	return Config("target")
}

// RepoDir is where YON writes a service or project (kind "services" or
// "projects"), relative to the repo root: under the target's default platform.
func RepoDir(kind, name string) string { return PlatformDir(DefaultPlatform(), kind, name) }

// PlatformDir is RepoDir under a given platform.
func PlatformDir(platform, kind, name string) string {
	return filepath.Join("platforms", platform, kind, name)
}

// DefaultPlatform: Kind syncs only platforms/sandbox, k3s every other one
// (clusters/k3s/addons/homelab.yaml). On k3s a service with no project is
// YON's own; a new project gets a platform of its own (ResolvePlatform).
func DefaultPlatform() string {
	switch Target() {
	case "k3s":
		return "yon"
	case "server":
		return ServerPlatform()
	}
	return "sandbox"
}

// ServerPlatform is the one platform a server syncs (clusters/server/addons):
// YON_PLATFORM, else $YON_HOME/platform, the same as kind-up.sh reads.
func ServerPlatform() string {
	if p := os.Getenv("YON_PLATFORM"); p != "" {
		return p
	}
	return Config("platform")
}

// ServerDomain is the server's domain (*.<domain> points at it): YON_DOMAIN,
// else $YON_HOME/domain, as kind-up.sh reads it.
func ServerDomain() string {
	if d := os.Getenv("YON_DOMAIN"); d != "" {
		return d
	}
	return Config("domain")
}

// Site is the settings folder this cluster uses, <service>/<site>/values.yaml:
// YON_SITE, else $YON_HOME/site, else "local". One repo can hold several servers'
// sites; Kind and k3s only ever sync "local". CheckSite vets the name.
func Site() string {
	if Target() != "server" {
		return "local"
	}
	return cmp.Or(os.Getenv("YON_SITE"), Config("site"), "local")
}

// CheckSite runs before every command: the site becomes a path in the repo.
func CheckSite() error {
	if !ValidName(Site()) {
		return fmt.Errorf("site %q (YON_SITE or %s) isn't a DNS label", Site(), filepath.Join(Home(), "site"))
	}
	return nil
}

// SiteValues is a service's settings at this site.
func SiteValues(serviceDir string) string { return filepath.Join(serviceDir, Site(), "values.yaml") }

// OtherSites lists the sites besides this one that have settings in a service's dir.
func OtherSites(serviceDir string) []string {
	files, _ := filepath.Glob(filepath.Join(serviceDir, "*", "values.yaml"))
	var out []string
	for _, f := range files {
		if s := filepath.Base(filepath.Dir(f)); s != Site() {
			out = append(out, s)
		}
	}
	return out
}

// Elsewhere: only other sites run the service. One with no settings at all is
// broken, not elsewhere, so commands still see it.
func Elsewhere(serviceDir string) bool {
	_, err := os.Stat(SiteValues(serviceDir))
	return err != nil && len(OtherSites(serviceDir)) > 0
}

// ResolvePlatform picks the platform a project lives in: the flag, else the
// k3s platform already holding the project, else a platform named after it
// (none: the default). A flag Kind or
// k3s wouldn't sync is an error, not a service that never deploys.
func ResolvePlatform(root, flag, project string) (string, error) {
	if Target() == "server" {
		// One business per cluster: anything else would never sync.
		p := ServerPlatform()
		if p == "" || (flag != "" && flag != p) {
			return "", fmt.Errorf("--platform %q: this server syncs only YON_PLATFORM (%q)", flag, p)
		}
		return p, nil
	}
	if Target() != "k3s" {
		if flag != "" && flag != "sandbox" {
			return "", fmt.Errorf("--platform %s: Kind syncs platforms/sandbox only", flag)
		}
		return "sandbox", nil
	}
	if flag != "" {
		if !ValidName(flag) || flag == "sandbox" {
			return "", fmt.Errorf("--platform %q: want a DNS label other than sandbox (Kind only)", flag)
		}
		return flag, nil
	}
	if project == "" {
		return DefaultPlatform(), nil
	}
	var found []string
	for _, f := range ProjectFiles(root) {
		if filepath.Base(filepath.Dir(f)) == project {
			found = append(found, strings.Split(filepath.ToSlash(f), "/")[1])
		}
	}
	switch len(found) {
	case 0:
		// One product, one business: a new project never joins another's platform.
		return project, nil
	case 1:
		return found[0], nil
	}
	return "", fmt.Errorf("project %s is in several platforms (%s): pass --platform", project, strings.Join(found, ", "))
}

// ProjectFiles lists the target's project.yaml files (relative to root),
// every platform's on k3s.
func ProjectFiles(root string) []string {
	files, _ := filepath.Glob(filepath.Join(root, PlatformDir("*", "projects", "*"), "project.yaml"))
	var out []string
	for _, f := range files {
		rel, _ := filepath.Rel(root, f)
		p := strings.Split(filepath.ToSlash(rel), "/")[1]
		if Target() == "server" && p != ServerPlatform() {
			continue
		}
		if Target() == "server" || (p == "sandbox") == (Target() != "k3s") {
			out = append(out, rel)
		}
	}
	return out
}

// SetTarget picks the cluster for yon and kind-up.sh: one at a time, they
// share host ports (8080, 127.0.0.1:443).
func SetTarget(t string) error {
	if t != "kind" && t != "k3s" && t != "server" {
		return fmt.Errorf("unknown target %q (kind, k3s or server)", t)
	}
	if err := os.MkdirAll(Home(), 0o755); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(Home(), "target"), []byte(t+"\n"), 0o644)
}

// Context is pinned on every kubectl call so a paused YON never hits another cluster.
// In a pod (yon serve, deploy Jobs) there's no kubeconfig to pin: empty
// means the pod's service account.
func Context() string {
	// The file, not Target(): a pod with YON_TARGET=k3s still has no kubeconfig.
	if Config("target") == "" && os.Getenv("KUBERNETES_SERVICE_HOST") != "" {
		return ""
	}
	switch Target() {
	case "k3s", "server":
		// server: its k3s kubeconfig, renamed to context server (README)
		return Target()
	}
	return "kind-" + Cluster
}

// ctxArgs prefixes kubectl args with --context, unless running in-cluster.
func ctxArgs(args ...string) []string {
	if c := Context(); c != "" {
		return append([]string{"--context", c}, args...)
	}
	return args
}

// refuseOnK3s guards the Kind lifecycle commands: k3s is host-installed, so
// kind delete / docker stop would miss at best and hit the wrong thing at worst.
func refuseOnK3s(op string) error {
	if Target() == "k3s" || Target() == "server" {
		return fmt.Errorf("%s is not a Kind cluster: YON won't %s it, use systemctl", Target(), op)
	}
	return nil
}

// Up runs kind-up.sh, which is idempotent and prints its URLs itself.
func Up(root string) error {
	return RunIn(root, filepath.Join(root, "scripts", "kind-up.sh"))
}

// AppClients registers the Keycloak client for an auth service (dir relative
// to root) and writes its OIDC_CLIENT_SECRET to yon-secrets.
func AppClients(root, dir string) error {
	return RunIn(root, filepath.Join(root, "scripts", "app-clients.sh"), dir)
}

// Down deletes the Kind cluster.
func Down() error {
	if err := refuseOnK3s("delete"); err != nil {
		return err
	}
	return Run("kind", "delete", "cluster", "--name", Cluster)
}
