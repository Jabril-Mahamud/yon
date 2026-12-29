package internal

import (
	"encoding/json"
	"fmt"
	"strings"
	"time"
)

// AppResource is one object an ArgoCD Application manages (.status.resources).
type AppResource struct {
	Group, Version, Kind, Namespace, Name string
}

// kubectl's TYPE.VERSION.GROUP/name; core kinds take the bare kind.
func (r AppResource) arg() string {
	t := r.Kind
	if r.Group != "" {
		t += "." + r.Version + "." + r.Group
	}
	return t + "/" + r.Name
}

func (r AppResource) deleteArgs() []string {
	args := []string{"delete", r.arg()}
	if r.Namespace != "" {
		args = append(args, "-n", r.Namespace)
	}
	return append(args, "--ignore-not-found", "--wait=false")
}

type managedApp struct {
	Metadata struct{ Name string }
	Spec     appSpec
	Status   struct{ Resources []AppResource }
}

// KubectlBytes is KubectlOutput as bytes, the shape ManagedBy and PruneApp take.
func KubectlBytes(args ...string) ([]byte, error) {
	out, err := KubectlOutput(args...)
	return []byte(out), err
}

func listApps(kubectl func(...string) ([]byte, error)) ([]managedApp, error) {
	out, err := kubectl("-n", "argocd", "get", "applications", "-o", "json")
	if err != nil {
		return nil, err
	}
	var l list[managedApp]
	if err := json.Unmarshal(out, &l); err != nil {
		return nil, fmt.Errorf("applications: %w", err)
	}
	return l.Items, nil
}

// ManagedBy finds the Application whose first values file is valuesFile
// (repo-relative, e.g. .../services/web/service.yaml) and what it manages.
// Read it before the removal is pushed: once ArgoCD drops the app, the list
// goes with it. No app (never synced) is an empty name, not an error.
func ManagedBy(kubectl func(...string) ([]byte, error), valuesFile string) (string, []AppResource, error) {
	apps, err := listApps(kubectl)
	if err != nil {
		return "", nil, err
	}
	for _, a := range apps {
		if _, file := a.Spec.valuesFile(); file == valuesFile {
			return a.Metadata.Name, a.Status.Resources, nil
		}
	}
	return "", nil, nil
}

// PruneApp deletes what app managed, once ArgoCD has dropped the app. Every
// ApplicationSet sets preserveResourcesOnDeletion, so nothing else does
// (yon #317); deleting earlier, self-heal puts it straight back. The
// YonPostgres claim goes too: its Role and Database are deletionPolicy Orphan,
// so the data stays on yon-pg.
func PruneApp(kubectl func(...string) ([]byte, error), app string, res []AppResource, timeout, every time.Duration) error {
	// Appsets poll git every 3 min; a refresh makes them see the push now.
	_, _ = kubectl("-n", "argocd", "annotate", "applicationset", "--all",
		"argocd.argoproj.io/application-set-refresh=true", "--overwrite")
	for deadline := time.Now().Add(timeout); ; time.Sleep(every) {
		apps, err := listApps(kubectl)
		if err == nil && !hasApp(apps, app) {
			break
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("ArgoCD still has %s after %s; once it's gone, delete what it left:\n%s", app, timeout, leftovers(res))
		}
	}
	var failed []AppResource
	for _, r := range res {
		if _, err := kubectl(r.deleteArgs()...); err != nil {
			failed = append(failed, r)
		}
	}
	if len(failed) > 0 {
		return fmt.Errorf("couldn't delete:\n%s", leftovers(failed))
	}
	return nil
}

func hasApp(apps []managedApp, name string) bool {
	for _, a := range apps {
		if a.Metadata.Name == name {
			return true
		}
	}
	return false
}

func leftovers(res []AppResource) string {
	var b strings.Builder
	for _, r := range res {
		fmt.Fprintf(&b, "  kubectl %s\n", strings.Join(r.deleteArgs(), " "))
	}
	return b.String()
}
