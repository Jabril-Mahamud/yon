package internal

import (
	"os"
	"strings"
	"testing"
	"time"
)

func mustRead(t *testing.T, path string) []byte {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// Fixtures are trimmed `kubectl get -o json` from the homelab k3s: a platform
// service (diun), a project service (media/jellyfin), an addon, a project app.
func TestServicesFromApps(t *testing.T) {
	st, err := ParseStatus(mustRead(t, "testdata/apps.json"), mustRead(t, "testdata/ingresses.json"),
		mustRead(t, "testdata/pods.json"), mustRead(t, "testdata/namespaces.json"), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if len(st.Services) != 2 || len(st.Platform) != 2 {
		t.Fatalf("want 2 services + 2 platform apps, got %+v", st)
	}
	diun, jf := st.Services[0], st.Services[1]
	if diun.Key() != "diun" || diun.Namespace != "diun" || diun.Dir != "platforms/yon/services/diun" {
		t.Errorf("diun: %+v", diun)
	}
	if jf.Key() != "media/jellyfin" || jf.Namespace != "media" || len(jf.Pods) != 1 {
		t.Errorf("jellyfin: %+v", jf)
	}
	// tls: false LAN host is plain http
	if in := jf.Instances[0]; in.Env != "dev" || in.URL != "http://jellyfin.home" || len(in.Tags) != 1 {
		t.Errorf("jellyfin instance: %+v", in)
	}
	if st.OtherURLs["argocd/argocd-server"] != "https://argocd.yon.localhost" {
		t.Errorf("unclaimed ingress missing: %v", st.OtherURLs)
	}
}

// One app per service on dev; its images become the instance's tags.
func TestInstanceTags(t *testing.T) {
	apps := `{"items":[` + kindApp("demo") + `]}`
	st, err := ParseStatus([]byte(apps), []byte(`{"items":[]}`), []byte(`{"items":[]}`), []byte(`{"items":[]}`), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if len(st.Services) != 1 || len(st.Services[0].Instances) != 1 {
		t.Fatalf("want one service with one instance, got %+v", st.Services)
	}
	in := st.Services[0].Instances[0]
	if in.Env != "dev" || strings.Join(in.Tags, ",") != "abc1234,@1234567" {
		t.Errorf("instance: %+v", in)
	}
}

func kindApp(name string) string {
	return `{"metadata":{"name":"` + name + `"},"spec":{"source":{"path":"charts/yon-service","helm":{"valueFiles":[
		"../../services/demo/service.yaml","../../services/demo/local/values.yaml"]}}},
		"status":{"sync":{"status":"Synced"},"health":{"status":"Healthy"},
		"summary":{"images":["localhost:5001/demo-backend:abc1234","localhost:5001/demo-frontend:abc1234","postgres@sha256:1234567890"]}}}`
}

// Problem: the UI grouped services by "project", a word ADR 0001 retires: one
// product's namespace and its owner were the same thing, and ops services
// belonged to nothing.
// Fix: every service gets a platform and a project from its namespace's labels
// (yon.dev/platform, yon.dev/project). A project label without a platform
// means a platform of its own, and no label means project <namespace> in platform yon.
func TestPlatformAndProjectFromLabels(t *testing.T) {
	st, err := ParseStatus(mustRead(t, "testdata/apps.json"), mustRead(t, "testdata/ingresses.json"),
		mustRead(t, "testdata/pods.json"), mustRead(t, "testdata/namespaces.json"), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	diun, jf := st.Services[0], st.Services[1]
	if diun.Platform != "yon" || diun.Project != "diun" {
		t.Errorf("unlabelled diun: platform %q project %q, want yon/diun", diun.Platform, diun.Project)
	}
	if jf.Platform != "media" || jf.Project != "media" {
		t.Errorf("labelled jellyfin: platform %q project %q, want media/media", jf.Platform, jf.Project)
	}

	bare := `{"items":[{"metadata":{"name":"media","labels":{"yon.dev/project":"media"}}}]}`
	if st, err = ParseStatus(mustRead(t, "testdata/apps.json"), mustRead(t, "testdata/ingresses.json"),
		mustRead(t, "testdata/pods.json"), []byte(bare), time.Now()); err != nil {
		t.Fatal(err)
	}
	if jf := st.Services[1]; jf.Platform != "media" {
		t.Errorf("project label only: platform %q, want its own (media)", jf.Platform)
	}

	labelled := `{"items":[{"metadata":{"name":"media","labels":{"yon.dev/platform":"acme","yon.dev/project":"video"}}}]}`
	st, err = ParseStatus(mustRead(t, "testdata/apps.json"), mustRead(t, "testdata/ingresses.json"),
		mustRead(t, "testdata/pods.json"), []byte(labelled), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if jf := st.Services[1]; jf.Platform != "acme" || jf.Project != "video" {
		t.Errorf("new labels must win over project: got %q/%q, want acme/video", jf.Platform, jf.Project)
	}
}

// The project page sorts services by purpose: the chart labels each service's
// Deployment and CronJobs yon.dev/group. Read from the workloads, not the pods,
// so a CronJob-only service (no pod between runs) or one scaled to 0 keeps it.
func TestGroupFromWorkload(t *testing.T) {
	apps := `{"items":[` + kindApp("demo") + `]}`
	st, err := ParseStatus([]byte(apps), []byte(`{"items":[]}`), []byte(`{"items":[]}`), []byte(`{"items":[]}`), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	workloads := `{"items":[{"kind":"CronJob","metadata":{"name":"demo-nightly","namespace":"demo","labels":{"app.kubernetes.io/name":"demo","yon.dev/group":"organise"}}}]}`
	if err := applyGroups(&st, []byte(workloads)); err != nil {
		t.Fatal(err)
	}
	if g := st.Services[0].Group; g != "organise" {
		t.Errorf("group = %q, want organise", g)
	}
}
