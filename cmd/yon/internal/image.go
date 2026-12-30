package internal

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
)

// Clone clones a repo into a temp dir; the caller removes it. Blobless, not
// shallow: ImageTag walks history for the last commit to the build inputs,
// and file contents are fetched for the checkout only.
func Clone(url string) (string, error) {
	dir, err := os.MkdirTemp("", "yon-src-")
	if err != nil {
		return "", err
	}
	if err := Run("git", "clone", "--filter=blob:none", "--quiet", url, dir); err != nil {
		os.RemoveAll(dir)
		return "", err
	}
	return dir, nil
}

// Registry is the yon-registry container (scripts/kind-up.sh). The same
// name works from the host (docker push) and from the node: containerd maps it
// to yon-registry:5000 on the kind network (certs.d/localhost:5001/hosts.toml).
const Registry = "localhost:5001"

func ImageRef(name, tag string) string { return Registry + "/" + name + ":" + tag }

// ImageTag is the source's short commit sha. Tags are immutable, so a new
// commit means a new ref in values.yaml and ArgoCD rolls the pods; no restart.
// Uncommitted changes (or no git) add a timestamp, else two builds share a tag.
// With an allowlist .dockerignore it's the last commit to the build inputs:
// YON deploying itself commits the new tag into its own repo, and that commit
// must not read as a new source.
func ImageTag(dir string) string {
	stamp := time.Now().UTC().Format("20060102150405")
	paths := buildInputs(dir)
	sha, err := exec.Command("git", append([]string{"-C", dir, "log", "-1", "--format=%h", "--"}, paths...)...).Output()
	if err != nil || len(sha) == 0 {
		return "build-" + stamp
	}
	tag := string(sha[:len(sha)-1])
	if dirty, _ := exec.Command("git", append([]string{"-C", dir, "status", "--porcelain", "--"}, paths...)...).Output(); len(dirty) > 0 {
		tag += "-" + stamp
	}
	return tag
}

// buildInputs reads an allowlist .dockerignore ("*", then "!path" lines) as
// git pathspecs, plus the files that define the build. Anything else (no file,
// a denylist) is the whole repo.
func buildInputs(dir string) []string {
	body, err := readSource(filepath.Join(dir, ".dockerignore"))
	if err != nil {
		return []string{"."}
	}
	var lines []string
	for _, l := range strings.Split(string(body), "\n") {
		if l = strings.TrimSpace(l); l != "" && !strings.HasPrefix(l, "#") {
			lines = append(lines, l)
		}
	}
	if len(lines) == 0 || lines[0] != "*" {
		return []string{"."}
	}
	paths := []string{".dockerignore", "Dockerfile"}
	for _, l := range lines[1:] {
		if p, ok := strings.CutPrefix(l, "!"); ok {
			paths = append(paths, strings.TrimSuffix(p, "/"))
		}
	}
	return paths
}

// HasImageRefs reports whether a values file already runs every ref: a rerun
// with an unchanged source can stop before the build.
func HasImageRefs(path string, refs map[string]string) (bool, error) {
	body, err := os.ReadFile(path)
	if err != nil {
		return false, err
	}
	for _, ref := range refs {
		// The ref must end there: abc1234 isn't abc1234-<stamp>.
		if !regexp.MustCompile(regexp.QuoteMeta(ref) + `([\s,}]|$)`).Match(body) {
			return false, nil
		}
	}
	return true, nil
}

// SetImageRefs points each image's `ref:` line in a values file at a new ref,
// image name -> ref. Line edits, not a re-render, so hand edits survive. Old
// unprefixed refs (hello:local) match too. An image missing from the file is
// looked up without legacy, its old prefix-less name, and renamed: a service
// added before it moved into a project keeps working with yon add --project.
// Reports whether the file changed.
func SetImageRefs(path string, refs map[string]string, legacy string) (bool, error) {
	body, err := os.ReadFile(path)
	if err != nil {
		return false, err
	}
	out := body
	for image, ref := range refs {
		// Anchored on "/" or "ref: " so demo never matches demo-backend.
		// Flow style ({ ref: x }) too, so the tag stops at "}" or ",".
		re := refPattern(image)
		if !re.Match(out) && legacy != "" {
			re = refPattern(strings.TrimPrefix(image, legacy))
		}
		if !re.Match(out) {
			return false, fmt.Errorf("%s: no image ref for %s", path, image)
		}
		out = re.ReplaceAll(out, []byte("${1}"+ref))
	}
	if string(out) == string(body) {
		return false, nil
	}
	return true, os.WriteFile(path, out, 0o644)
}

func refPattern(image string) *regexp.Regexp {
	// An anchor (ref: &yon <image>) stays in the kept prefix.
	return regexp.MustCompile(`(\bref:\s*(?:&[\w-]+\s+)?)(?:[^\s,}]+/)?` + regexp.QuoteMeta(image) + `:[^\s,}]+`)
}

// The plan format moves with railpack; keep this in step with mise.toml.
const railpackFrontend = "ghcr.io/railwayapp/railpack-frontend:v0.40.1"

// run is the seam tests swap to capture build argv.
var run = Run

// pushRef is where the build pushes ref. In a pod the registry has another
// name (YON_PUSH_REGISTRY, yon-registry:5000 on Kind); values.yaml keeps
// ImageRef's localhost:5001, the only name nodes pull from.
func pushRef(ref string) string {
	if r := os.Getenv("YON_PUSH_REGISTRY"); r != "" {
		return r + strings.TrimPrefix(ref, Registry)
	}
	return ref
}

// pullHost is where to ask the registry what it holds. On a server, pushes go to a
// port that only takes buildkitd's certificate; reads have their own.
func pullHost() string {
	if r := os.Getenv("YON_PULL_REGISTRY"); r != "" {
		return r
	}
	return pushRef(Registry)
}

// BuildAndPush builds ref and pushes it to the YON registry, where the
// cluster pulls it like any cloud registry. buildArgs are KEY=VALUE,
// Dockerfile builds only. With YON_BUILDKIT set (a pod: no Docker daemon)
// the remote builder pushes as it builds.
func BuildAndPush(ref, dir string, buildArgs []string) error {
	ref = pushRef(ref)
	build, err := builder()
	if err != nil {
		return err
	}
	switch {
	case HasDockerfile(dir):
		err = dockerBuild(build, ref, dir, buildArgs)
	case len(buildArgs) > 0:
		err = fmt.Errorf("--build-arg needs a Dockerfile in %s; Railpack builds take none", dir)
	default:
		err = railpackBuild(build, ref, dir)
	}
	if err != nil || os.Getenv("YON_BUILDKIT") != "" {
		return err
	}
	if err := run("docker", "push", ref); err != nil {
		return fmt.Errorf("%w (is yon-registry running? yon up starts it)", err)
	}
	return nil
}

// builder returns the build argv prefix: plain docker, or the remote
// buildkitd at YON_BUILDKIT, registered as builder "yon" on first use.
func builder() ([]string, error) {
	addr := os.Getenv("YON_BUILDKIT")
	if addr == "" {
		return nil, nil
	}
	if exec.Command("docker", "buildx", "inspect", "yon").Run() != nil {
		create := []string{"buildx", "create", "--name", "yon", "--driver", "remote"}
		// A mounted cert-manager Secret; k3s's loopback buildkitd has none
		if d := os.Getenv("YON_BUILDKIT_TLS"); d != "" {
			create = append(create, "--driver-opt", "cacert="+d+"/ca.crt,cert="+d+"/tls.crt,key="+d+"/tls.key")
		}
		if err := run("docker", append(create, addr)...); err != nil {
			return nil, err
		}
	}
	return []string{"buildx", "build", "--builder", "yon", "--push"}, nil
}

func dockerBuild(build []string, ref, dir string, buildArgs []string) error {
	args := []string{"build"}
	if build != nil {
		args = slices.Clone(build)
	}
	args = append(args, "-t", ref)
	for _, a := range buildArgs {
		args = append(args, "--build-arg", a)
	}
	return run("docker", append(args, dir)...)
}

// railpackBuild detects the stack and start command, then builds through
// Railpack's BuildKit frontend. ponytail: chosen over Cloud Native Buildpacks
// because pack can't export into Docker's containerd image store; this is
// plain buildx, so it works wherever docker build does.
func railpackBuild(build []string, ref, dir string) error {
	if _, err := exec.LookPath("railpack"); err != nil {
		return fmt.Errorf("no Dockerfile in %s and railpack isn't installed: run `mise install` in the YON repo", dir)
	}
	// Plan goes to a temp dir so a local source tree isn't touched.
	tmp, err := os.MkdirTemp("", "yon-plan-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmp)
	plan := filepath.Join(tmp, "railpack-plan.json")
	if err := run("railpack", "prepare", dir, "--plan-out", plan); err != nil {
		return err
	}
	if build == nil {
		build = []string{"buildx", "build", "--load"}
	}
	return run("docker", append(slices.Clone(build), "-t", ref,
		"--build-arg", "BUILDKIT_SYNTAX="+railpackFrontend, "-f", plan, dir)...)
}
