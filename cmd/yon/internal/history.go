package internal

import (
	"fmt"
	"maps"
	"net/http"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
)

// Release is one change to a service's image refs, read from git: the
// GitOps repo is the deploy log, so there's no release store to keep.
type Release struct {
	Commit  string            `json:"commit"`
	Date    string            `json:"date"`
	Author  string            `json:"author"`
	Subject string            `json:"subject"`
	Images  map[string]string `json:"images"` // image name -> tag, yon-registry images only
}

// Tag is the release's tag, or several joined when components differ.
func (r Release) Tag() string {
	tags := slices.Sorted(maps.Values(r.Images))
	return strings.Join(slices.Compact(tags), ",")
}

var registryRef = regexp.MustCompile(`\bref:\s*` + regexp.QuoteMeta(Registry) + `/([^:\s]+):([^\s,}]+)`)

// ParseImages pulls yon-built images out of a values file; upstream
// images (postgres, curl) aren't deploys.
func ParseImages(values string) map[string]string {
	imgs := map[string]string{}
	for _, m := range registryRef.FindAllStringSubmatch(values, -1) {
		imgs[m[1]] = m[2]
	}
	return imgs
}

// History lists releases of the service at dir, newest first: commits to
// local/values.yaml whose YON images differ from the one before.
func History(root, dir string) ([]Release, error) {
	path := filepath.Join(dir, "local", "values.yaml")
	log, err := Output("git", "-C", root, "log", "--format=%h%x09%aI%x09%an%x09%s", "--", path)
	if err != nil {
		return nil, err
	}
	var all []Release
	for _, line := range lines(log) {
		f := strings.SplitN(line, "\t", 4)
		if len(f) < 4 {
			continue
		}
		body, err := Output("git", "-C", root, "show", f[0]+":"+path)
		if err != nil {
			continue // file renamed or added in a later commit
		}
		all = append(all, Release{Commit: f[0], Date: f[1], Author: f[2], Subject: f[3], Images: ParseImages(body)})
	}
	return dedupe(all), nil
}

// dedupe keeps the oldest commit of each run of identical images (host or
// comment edits aren't releases). Input and output are newest first.
func dedupe(rs []Release) []Release {
	var out []Release
	for i, r := range rs {
		if len(r.Images) == 0 {
			continue
		}
		if i+1 < len(rs) && maps.Equal(r.Images, rs[i+1].Images) {
			continue
		}
		out = append(out, r)
	}
	return out
}

// Previous is the release before the current one, what rollback goes to.
func Previous(rs []Release) (Release, error) {
	if len(rs) < 2 {
		return Release{}, fmt.Errorf("no earlier release to roll back to")
	}
	return rs[1], nil
}

// RefsFor turns image -> tag into image -> full ref for SetImageRefs.
func RefsFor(images map[string]string) map[string]string {
	refs := map[string]string{}
	for img, tag := range images {
		refs[img] = ImageRef(img, tag)
	}
	return refs
}

// RetagAll points every YON image at one tag: `yon deploy --tag`.
func RetagAll(images map[string]string, tag string) map[string]string {
	out := map[string]string{}
	for img := range images {
		out[img] = tag
	}
	return out
}

var manifestTypes = []string{
	"application/vnd.oci.image.index.v1+json",
	"application/vnd.oci.image.manifest.v1+json",
	"application/vnd.docker.distribution.manifest.list.v2+json",
	"application/vnd.docker.distribution.manifest.v2+json",
}

// CheckPushed fails before a commit that would leave pods in ImagePullBackOff.
func CheckPushed(images map[string]string) error {
	client := http.Client{Timeout: 5 * time.Second}
	host := pushRef(Registry) // in a pod, the registry's other name
	for img, tag := range images {
		req, _ := http.NewRequest(http.MethodHead, "http://"+host+"/v2/"+img+"/manifests/"+tag, nil)
		// buildx pushes OCI indexes; without Accept the registry 404s them.
		req.Header.Set("Accept", strings.Join(manifestTypes, ", "))
		resp, err := client.Do(req)
		if err != nil {
			return fmt.Errorf("registry %s: %w", host, err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			return fmt.Errorf("%s:%s isn't in the registry (%s): build it with `yon add`", img, tag, resp.Status)
		}
	}
	return nil
}

func lines(s string) []string {
	return strings.FieldsFunc(s, func(r rune) bool { return r == '\n' })
}
