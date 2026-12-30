package internal

import (
	"cmp"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// RenderArgs is `helm template` with the value files in the ApplicationSets'
// order (addons/services.yaml, project-services.yaml, homelab.yaml): shared
// service.yaml, then the site's values.yaml. YON_CHARTS is a YON checkout's charts/,
// for a repo that holds only platforms/.
func RenderArgs(root string, ref ServiceRef) []string {
	dir := filepath.Join(root, ref.Dir)
	args := []string{"template", ref.ID, filepath.Join(cmp.Or(os.Getenv("YON_CHARTS"), filepath.Join(root, "charts")), "yon-service"),
		"-f", filepath.Join(dir, "service.yaml"), "-f", SiteValues(dir)}
	if ref.Project != "" {
		args = append(args, "--set", "namespace="+ref.Project)
	}
	return args
}

// CheckCharts fails with what to do, where helm would only miss a path.
func CheckCharts(root string) error {
	if _, err := os.Stat(RenderArgs(root, ServiceRef{})[2]); err != nil {
		return fmt.Errorf("the charts live in the YON repo: set YON_CHARTS=<YON checkout>/charts, at the server's release")
	}
	return nil
}

// AllServices finds every service dir in the repo, every platform's and site's.
func AllServices(root string) ([]ServiceRef, error) {
	var refs []ServiceRef
	for _, pattern := range []string{"platforms/*/services/*", "platforms/*/projects/*/services/*"} {
		dirs, err := filepath.Glob(filepath.Join(root, pattern, "service.yaml"))
		if err != nil {
			return nil, err
		}
		for _, f := range dirs {
			rel, _ := filepath.Rel(root, filepath.Dir(f))
			sv := newServiceView(rel)
			id := sv.Name
			if sv.dirProject != "" {
				id = sv.dirProject + "-" + sv.Name
			}
			refs = append(refs, ServiceRef{Dir: rel, ID: id, Name: sv.Name, Project: sv.dirProject})
		}
	}
	sort.Slice(refs, func(i, j int) bool { return refs[i].Dir < refs[j].Dir })
	return refs, nil
}

// FreeID refuses an id another service has: project a's "b-web" and project
// a-b's "web" would share a source Secret, a database and an ArgoCD app name.
func FreeID(root, id string) error {
	refs, err := AllServices(root)
	if err != nil {
		return err
	}
	for _, r := range refs {
		if r.ID == id {
			return fmt.Errorf("another service already uses the id %s: pick another --name", id)
		}
	}
	return nil
}

// Lint is what `yon validate` checks without a cluster: names and secret
// keys the chart would carry into k8s, then a full render.
func Lint(root string, ref ServiceRef) error {
	if !ValidName(ref.Name) {
		return fmt.Errorf("name %q isn't a DNS label", ref.Name)
	}
	body, err := os.ReadFile(filepath.Join(root, ref.Dir, "service.yaml"))
	if err != nil {
		return err
	}
	for _, k := range DeclaredSecrets(string(body)) {
		if !ValidSecretKey(k) {
			return fmt.Errorf("secret %q isn't a valid env var name", k)
		}
	}
	_, err = quietOutput("helm", RenderArgs(root, ref)...)
	return err
}

// quietOutput keeps helm's stderr for the error instead of the terminal.
func quietOutput(name string, args ...string) (string, error) {
	var stderr strings.Builder
	out, err := outputWithStderr(&stderr, name, args...)
	if err != nil {
		return "", fmt.Errorf("%s", strings.TrimSpace(stderr.String()))
	}
	return out, nil
}
