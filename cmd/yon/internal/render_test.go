package internal

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const repoRoot = "../../.."

// Same order as the ApplicationSets, or a render disagrees with what ArgoCD syncs.
func TestRenderValueOrder(t *testing.T) {
	args := RenderArgs("testdata", ServiceRef{Dir: "platforms/sandbox/services/demo", ID: "demo", Name: "demo"})
	var files []string
	for i, a := range args {
		if a == "-f" {
			files = append(files, filepath.Base(filepath.Dir(args[i+1]))+"/"+filepath.Base(args[i+1]))
		}
	}
	if strings.Join(files, " ") != "demo/service.yaml local/values.yaml" {
		t.Errorf("value files: %v", files)
	}
}

func TestRenderProjectNamespace(t *testing.T) {
	args := RenderArgs(repoRoot, ServiceRef{Dir: "platforms/sandbox/projects/team-alpha/services/web", ID: "team-alpha-web", Name: "web", Project: "team-alpha"})
	if got := strings.Join(args[len(args)-2:], " "); got != "--set namespace=team-alpha" {
		t.Errorf("tail: %q", got)
	}
}

func TestAllServices(t *testing.T) {
	refs, err := AllServices(repoRoot)
	if err != nil {
		t.Fatal(err)
	}
	byDir := map[string]ServiceRef{}
	for _, r := range refs {
		byDir[r.Dir] = r
	}
	if r := byDir["platforms/sandbox/projects/team-alpha/services/web"]; r.ID != "team-alpha-web" || r.Project != "team-alpha" {
		t.Errorf("web: %+v", r)
	}
	// sandbox has no platform services in the repo; testdata keeps one.
	refs, err = AllServices("testdata")
	if err != nil || len(refs) != 1 || refs[0].Dir != "platforms/sandbox/services/demo" || refs[0].ID != "demo" || refs[0].Project != "" {
		t.Errorf("testdata: %+v, %v", refs, err)
	}
}

// Problem: the chart moved to charts/yon-service in the rename and `yon render` kept the old path.
// Fix: RenderArgs points at a chart that exists in the repo.
// Context: helm fails with "path not found" only at run time, so nothing else catches it.
func TestRenderChartExists(t *testing.T) {
	args := RenderArgs(repoRoot, ServiceRef{Dir: "platforms/sandbox/projects/team-alpha/services/web", ID: "team-alpha-web", Name: "web", Project: "team-alpha"})
	if _, err := os.Stat(filepath.Join(args[2], "Chart.yaml")); err != nil {
		t.Errorf("chart %s: %v", args[2], err)
	}
}

// A business repo has no charts/: say so, not helm's "path not found".
func TestCheckCharts(t *testing.T) {
	t.Setenv("YON_CHARTS", "")
	if err := CheckCharts(t.TempDir()); err == nil || !strings.Contains(err.Error(), "YON_CHARTS") {
		t.Errorf("no charts/: %v, want an error naming YON_CHARTS", err)
	}
	t.Setenv("YON_CHARTS", filepath.Join(repoRoot, "charts"))
	if err := CheckCharts(t.TempDir()); err != nil {
		t.Errorf("YON_CHARTS set: %v", err)
	}
}
