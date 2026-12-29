package internal

import (
	"encoding/json"
	"net/http"
	"os"
	"regexp"
	"strings"
	"testing"
)

// Problem: a hand-written API spec drifts: a route added to server.go never
// reaches /api/docs, or the spec documents one that's gone.
// Fix: every `api.HandleFunc("METHOD /path")` in server.go has a matching
// openapi.json path + method, and the spec has nothing server.go doesn't serve.
// Context: the spec is hand-written (7 routes, no codegen); this test is what
// keeps it honest. The docs routes themselves aren't part of the spec.
func TestOpenAPIMatchesRoutes(t *testing.T) {
	src, err := os.ReadFile("server.go")
	if err != nil {
		t.Fatal(err)
	}
	served := map[string]bool{}
	for _, m := range regexp.MustCompile(`api\.HandleFunc\("(\w+) (/api/[^"]+)"`).FindAllStringSubmatch(string(src), -1) {
		if !strings.HasPrefix(m[2], "/api/docs") && m[2] != "/api/openapi.json" {
			served[strings.ToLower(m[1])+" "+m[2]] = true
		}
	}
	if len(served) == 0 {
		t.Fatal("found no api.HandleFunc routes in server.go")
	}
	var spec struct {
		Paths map[string]map[string]any `json:"paths"`
	}
	if err := json.Unmarshal(openAPIJSON, &spec); err != nil {
		t.Fatalf("openapi.json: %v", err)
	}
	documented := map[string]bool{}
	for path, ops := range spec.Paths {
		for method := range ops {
			documented[method+" "+path] = true
		}
	}
	for r := range served {
		if !documented[r] {
			t.Errorf("served but not in openapi.json: %s", r)
		}
	}
	for r := range documented {
		if !served[r] {
			t.Errorf("in openapi.json but not served: %s", r)
		}
	}
}

// Problem: the docs need to be reachable by any logged-in user, and only by them.
// Fix: /api/openapi.json and /api/docs sit behind the same auth as the API.
func TestDocsServed(t *testing.T) {
	ts := newTestServer(t, &fakeKube{})
	if code, body := call(t, ts, "GET", "/api/openapi.json", "yon-users", ""); code != http.StatusOK || !strings.Contains(body, `"openapi"`) {
		t.Errorf("openapi.json = %d %.80s", code, body)
	}
	if code, body := call(t, ts, "GET", "/api/docs", "yon-users", ""); code != http.StatusOK || !strings.Contains(body, "/api/openapi.json") {
		t.Errorf("docs = %d %.80s", code, body)
	}
	if code, _ := call(t, ts, "GET", "/api/docs", "-", ""); code != http.StatusUnauthorized {
		t.Errorf("docs without login = %d, want 401", code)
	}
}
