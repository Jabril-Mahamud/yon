package internal

import (
	"embed"
	"io/fs"
	"net/http"
	"path"
)

// web/ builds into ui/dist (vite.config.ts). all: keeps ui/.gitkeep, so the
// pattern matches in a Go-only build too (v2 gotcha 7).
//
//go:embed all:ui
var uiFS embed.FS

// webDist is the built SPA, or nil when web/ wasn't built: the placeholder
// index.html answers then. A var so tests swap in an fstest.MapFS.
var webDist fs.FS = func() fs.FS {
	dist, err := fs.Sub(uiFS, "ui/dist")
	if err != nil {
		return nil
	}
	if _, err := fs.Stat(dist, "index.html"); err != nil {
		return nil
	}
	return dist
}()

// web serves real files from the build, and index.html for any other path so
// the client router owns /deploys, /projects, ...
func web(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if webDist == nil {
		static("text/html; charset=utf-8", indexHTML)(w, r)
		return
	}
	name := path.Clean(r.URL.Path)[1:]
	if name == "" {
		name = "index.html"
	}
	if _, err := fs.Stat(webDist, name); err != nil {
		name = "index.html"
	}
	if name == "index.html" {
		// A new build changes the hashed asset names; never cache the page that names them.
		w.Header().Set("Cache-Control", "no-cache")
	}
	http.ServeFileFS(w, r, webDist, name)
}
