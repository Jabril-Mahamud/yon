package internal

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"testing/fstest"
)

// Problem: the UI is a single-page app: a reload on /deploys or a shared
// /?svc=x link 404s unless the server answers every non-API path with index.html.
// Fix: real files under ui/dist are served as-is, anything else gets index.html;
// /api and /healthz keep their own handlers.
// Context: go test and a Go-only build run without node, so with no ui/dist the
// embedded placeholder page answers instead.
func TestWebServesSPA(t *testing.T) {
	old := webDist
	t.Cleanup(func() { webDist = old })
	webDist = fstest.MapFS{
		"index.html":        {Data: []byte("<div id=root>spa</div>")},
		"assets/index-1.js": {Data: []byte("console.log(1)")},
	}
	ts := httptest.NewServer((&Server{}).Handler())
	defer ts.Close()

	for path, want := range map[string]string{
		"/":                  "spa",
		"/deploys":           "spa",
		"/projects?x=1":      "spa",
		"/assets/index-1.js": "console.log(1)",
		"/healthz":           "ok",
	} {
		resp, err := http.Get(ts.URL + path)
		if err != nil {
			t.Fatal(err)
		}
		var b strings.Builder
		buf := make([]byte, 512)
		n, _ := resp.Body.Read(buf)
		b.Write(buf[:n])
		resp.Body.Close()
		if resp.StatusCode != 200 || !strings.Contains(b.String(), want) {
			t.Errorf("GET %s = %d %q, want %q", path, resp.StatusCode, b.String(), want)
		}
	}
	if resp, _ := http.Get(ts.URL + "/api/nope"); resp.StatusCode != http.StatusUnauthorized {
		t.Errorf("/api/nope = %d, want the API's 401, not the SPA", resp.StatusCode)
	}
}

func TestWebPlaceholderWithoutBuild(t *testing.T) {
	old := webDist
	t.Cleanup(func() { webDist = old })
	webDist = nil
	ts := httptest.NewServer((&Server{}).Handler())
	defer ts.Close()
	resp, err := http.Get(ts.URL + "/")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	buf := make([]byte, 1024)
	n, _ := resp.Body.Read(buf)
	if !strings.Contains(string(buf[:n]), "/api/docs") {
		t.Errorf("placeholder = %q", buf[:n])
	}
}
