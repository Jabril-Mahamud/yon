package internal

import (
	"strings"
	"testing"
	"time"
)

const pruneApps = `{"items":[
 {"metadata":{"name":"homelab-shop-web"},
  "spec":{"source":{"path":"charts/yon-service","helm":{"valueFiles":["../../platforms/shop/projects/shop/services/web/service.yaml","../../platforms/shop/projects/shop/services/web/local/values.yaml"]}}},
  "status":{"resources":[
   {"version":"v1","kind":"Service","namespace":"shop","name":"web"},
   {"group":"apps","version":"v1","kind":"Deployment","namespace":"shop","name":"web"},
   {"group":"yon.dev","version":"v1alpha1","kind":"YonPostgres","namespace":"shop","name":"web"}]}},
 {"metadata":{"name":"homelab-project-shop"},
  "spec":{"source":{"path":"charts/yon-project","helm":{"valueFiles":["../../platforms/shop/projects/shop/project.yaml"]}}},
  "status":{"resources":[
   {"version":"v1","kind":"Namespace","name":"shop"},
   {"group":"argoproj.io","version":"v1alpha1","kind":"AppProject","namespace":"argocd","name":"shop"}]}}]}`

// fakeArgo answers `get applications` with pruneApps until the app has been
// asked about `polls` times, then without it; it logs every other call.
func fakeArgo(polls int) (func(...string) ([]byte, error), *[]string) {
	var calls []string
	n := 0
	return func(args ...string) ([]byte, error) {
		cmd := strings.Join(args, " ")
		if strings.Contains(cmd, "get applications") {
			if n++; n > polls {
				return []byte(`{"items":[]}`), nil
			}
			return []byte(pruneApps), nil
		}
		calls = append(calls, cmd)
		return nil, nil
	}, &calls
}

func TestManagedByFindsTheAppByValuesFile(t *testing.T) {
	kubectl, _ := fakeArgo(99)
	name, res, err := ManagedBy(kubectl, "platforms/shop/projects/shop/services/web/service.yaml")
	if err != nil || name != "homelab-shop-web" || len(res) != 3 {
		t.Fatalf("got %q %v (%v)", name, res, err)
	}
	if name, _, _ := ManagedBy(kubectl, "platforms/shop/projects/shop/project.yaml"); name != "homelab-project-shop" {
		t.Errorf("project app = %q", name)
	}
	if name, _, err := ManagedBy(kubectl, "platforms/shop/services/gone/service.yaml"); name != "" || err != nil {
		t.Errorf("missing app = %q (%v), want none", name, err)
	}
}

// The appsets keep resources when an app goes (preserveResourcesOnDeletion),
// so PruneApp deletes them itself, but only once ArgoCD has let go of them:
// deleting earlier and self-heal puts them straight back.
func TestPruneAppDeletesAfterTheAppIsGone(t *testing.T) {
	kubectl, calls := fakeArgo(2)
	_, res, _ := ManagedBy(kubectl, "platforms/shop/projects/shop/services/web/service.yaml")
	if err := PruneApp(kubectl, "homelab-shop-web", res, time.Second, time.Millisecond); err != nil {
		t.Fatal(err)
	}
	got := strings.Join(*calls, "\n")
	for _, want := range []string{
		"annotate applicationset --all",
		"delete Service/web -n shop --ignore-not-found --wait=false",
		"delete Deployment.v1.apps/web -n shop --ignore-not-found --wait=false",
		"delete YonPostgres.v1alpha1.yon.dev/web -n shop --ignore-not-found --wait=false",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("missing %q in:\n%s", want, got)
		}
	}
	if i, j := strings.Index(got, "annotate"), strings.Index(got, "delete"); i > j {
		t.Errorf("deleted before nudging the appsets:\n%s", got)
	}
}

func TestPruneAppNamespaceIsClusterScoped(t *testing.T) {
	kubectl, calls := fakeArgo(1) // ManagedBy takes the one poll that still lists it
	_, res, _ := ManagedBy(kubectl, "platforms/shop/projects/shop/project.yaml")
	if err := PruneApp(kubectl, "homelab-project-shop", res, time.Second, time.Millisecond); err != nil {
		t.Fatal(err)
	}
	got := strings.Join(*calls, "\n")
	if !strings.Contains(got, "delete Namespace/shop --ignore-not-found --wait=false") {
		t.Errorf("namespace delete missing or namespaced:\n%s", got)
	}
}

// Still there at the deadline: delete nothing, print what to run by hand.
func TestPruneAppTimesOutWithoutDeleting(t *testing.T) {
	kubectl, calls := fakeArgo(1 << 30)
	_, res, _ := ManagedBy(kubectl, "platforms/shop/projects/shop/services/web/service.yaml")
	err := PruneApp(kubectl, "homelab-shop-web", res, 5*time.Millisecond, time.Millisecond)
	if err == nil || !strings.Contains(err.Error(), "kubectl delete Deployment.v1.apps/web -n shop") {
		t.Fatalf("err = %v, want the leftover commands", err)
	}
	if strings.Contains(strings.Join(*calls, "\n"), "delete ") {
		t.Errorf("deleted while ArgoCD still had the app:\n%s", *calls)
	}
}

// A split repo's apps render from two sources; reading only .spec.source, yon rm
// found no app and left everything running, and the UI listed no services.
func TestSplitRepoAppsAreFound(t *testing.T) {
	two := strings.NewReplacer(`"source":{`, `"sources":[{"ref":"values"},{`, `]}}},`, `]}}]},`, "../../", "$values/").Replace(pruneApps)
	name, res, err := ManagedBy(func(...string) ([]byte, error) { return []byte(two), nil }, "platforms/shop/projects/shop/services/web/service.yaml")
	if err != nil || name != "homelab-shop-web" || len(res) != 3 {
		t.Fatalf("got %q %v (%v)", name, res, err)
	}
	none := []byte(`{"items":[]}`)
	st, err := ParseStatus([]byte(two), none, none, none, time.Now())
	if err != nil || len(st.Services) != 1 || st.Services[0].Key() != "shop/web" {
		t.Errorf("services: %+v (%v)", st.Services, err)
	}
}
