package internal

import (
	"testing"
	"time"
)

func TestQuantity(t *testing.T) {
	for q, want := range map[string]float64{"4": 4, "320m": 0.32, "16Gi": 16 << 30, "10496Mi": 10496 << 20, "": 0} {
		if got := Quantity(q); got != want {
			t.Errorf("%q: got %v want %v", q, got, want)
		}
	}
}

func TestQuotaNear(t *testing.T) {
	raw := `{"items":[
	  {"metadata":{"namespace":"a"},"status":{"hard":{"pods":"20","limits.memory":"10Gi"},"used":{"pods":"2","limits.memory":"9300Mi"}}},
	  {"metadata":{"namespace":"b"},"status":{"hard":{"pods":"20"},"used":{"pods":"18"}}}]}`
	peaks, err := QuotaPeaks([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	if a := peaks["a"]; a.Peak != "limits.memory" || len(a.Flags) != 1 {
		t.Errorf("a at 0.908 of memory should warn: %+v", a)
	}
	if b := peaks["b"]; b.PeakUse != 0.9 || len(b.Flags) != 0 {
		t.Errorf("b at exactly 0.9 shouldn't: %+v", b)
	}
}

// Problem: the UI needs platforms holding projects, but projects only exist as
// namespaces: a project with no services yet would vanish from a list built
// from services alone.
// Fix: Platforms groups every service namespace plus every project- or project-
// labelled namespace, counts services per project and platform, and carries
// each project's quota peak.
// Context: one pure function over ParseStatus + QuotaPeaks backs all three
// read routes (/api/platforms, /api/platforms/{p}, /api/projects/{p}).
func TestPlatformsGroupProjects(t *testing.T) {
	st, err := ParseStatus(mustRead(t, "testdata/apps.json"), mustRead(t, "testdata/ingresses.json"),
		mustRead(t, "testdata/pods.json"), mustRead(t, "testdata/namespaces.json"), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	peaks := map[string]ProjectView{"media": {Peak: "pods", PeakUse: 0.5}}
	ps := Platforms(st, peaks)
	if len(ps) != 2 || ps[0].Name != "media" || ps[1].Name != "yon" {
		t.Fatalf("want platforms media, yon; got %+v", ps)
	}
	home := ps[0]
	if home.Services != 1 || len(home.Projects) != 2 {
		t.Fatalf("media: want 1 service in 2 projects (cookbooks is empty), got %+v", home)
	}
	cb, media := home.Projects[0], home.Projects[1]
	if cb.Name != "cookbooks" || cb.Services != 0 || cb.Platform != "media" {
		t.Errorf("empty project cookbooks: %+v", cb)
	}
	if media.Name != "media" || media.Services != 1 || media.Peak != "pods" || media.PeakUse != 0.5 {
		t.Errorf("media: %+v", media)
	}
	if n := ps[1]; n.Services != 1 || len(n.Projects) != 1 || n.Projects[0].Name != "diun" {
		t.Errorf("yon: %+v", n)
	}
}

// Problem: a platform service's own namespace (diun) listed as a project, beside
// real ones, with an empty quota bar: the UI couldn't tell them apart.
// Fix: platformService marks a namespace without the yon.dev/project label.
func TestPlatformsMarkPlatformServices(t *testing.T) {
	st, err := ParseStatus(mustRead(t, "testdata/apps.json"), mustRead(t, "testdata/ingresses.json"),
		mustRead(t, "testdata/pods.json"), mustRead(t, "testdata/namespaces.json"), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	ps := Platforms(st, nil)
	if media := ps[0].Projects[1]; media.PlatformService {
		t.Errorf("media is a project: %+v", media)
	}
	if diun := ps[1].Projects[0]; !diun.PlatformService {
		t.Errorf("diun is a platform service: %+v", diun)
	}
}
