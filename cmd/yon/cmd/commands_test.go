package cmd

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// A project lands on origin once; rm refuses while it has services, so it
// never takes a database down as a side effect, then removes it when empty.
func TestProjectCreateThenRm(t *testing.T) {
	root, origin, git := testRepo(t)
	fake, _ := fakeBins(t)
	writeFile(t, filepath.Join(fake, "kubectl.out"), `{"items":[]}`)
	dir := filepath.Join(root, "platforms", "sandbox", "projects", "alpha")

	if err := ensureProject(root, "sandbox", "alpha"); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(dir, "project.yaml")); err != nil {
		t.Fatal(err)
	}
	if err := ensureProject(root, "sandbox", "alpha"); err != nil {
		t.Fatal(err)
	}
	if got := lastSubjects(git, origin, "2"); !slices.Equal(got, []string{"feat: add alpha project", "init"}) {
		t.Fatalf("origin log %v, want one project commit", got)
	}

	writeFile(t, filepath.Join(dir, "services", "web", "service.yaml"), "service:\n  name: web\n")
	projectRmYes = true
	t.Cleanup(func() { projectRmYes = false })
	if err := runProjectRm(nil, []string{"alpha"}); err == nil || !strings.Contains(err.Error(), "still has 1 services") {
		t.Fatalf("rm with a service = %v, want a refusal", err)
	}
	os.RemoveAll(filepath.Join(dir, "services"))
	if err := runProjectRm(nil, []string{"alpha"}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(dir); !os.IsNotExist(err) {
		t.Errorf("project dir still there: %v", err)
	}
	if got := lastSubjects(git, origin, "1"); got[0] != "feat: remove alpha project" {
		t.Errorf("origin head %q", got[0])
	}
	if err := runProjectRm(nil, []string{"alpha"}); err == nil {
		t.Error("rm of a missing project succeeded")
	}
}

func TestProjectListCountsServices(t *testing.T) {
	root, _, _ := testRepo(t)
	fake, _ := fakeBins(t)
	writeFile(t, filepath.Join(fake, "kubectl.out"), `{"items":[]}`)
	p := filepath.Join(root, "platforms", "sandbox", "projects", "alpha")
	writeFile(t, filepath.Join(p, "project.yaml"), "project:\n  name: alpha\n")
	writeFile(t, filepath.Join(p, "services", "a", "service.yaml"), "")
	writeFile(t, filepath.Join(p, "services", "b", "service.yaml"), "")

	output = "json"
	t.Cleanup(func() { output = "text" })
	out, err := stdout(t, func() error { return runProjectList(nil, nil) })
	if err != nil {
		t.Fatal(err)
	}
	var got []struct {
		Name     string
		Services int
	}
	if err := json.Unmarshal([]byte(out), &got); err != nil || len(got) != 1 || got[0].Services != 2 {
		t.Fatalf("project list = %s (%v), want alpha with 2 services", out, err)
	}
}

// set stores the value before declaring the key (the ExternalSecret wants a
// declared key at once), and the value goes in on stdin, never argv.
func TestSecretSetListRm(t *testing.T) {
	root, origin, git := testRepo(t)
	fake, calls := fakeBins(t)
	svc := filepath.Join(root, "platforms", "sandbox", "services", "demo")
	writeFile(t, filepath.Join(svc, "service.yaml"), "service:\n  name: demo\n")
	git(root, "add", ".")
	git(root, "commit", "-qm", "add demo")
	git(root, "push", "-q", "origin", "main")

	t.Setenv("YON_SECRET_API_KEY", "s3cret")
	if err := runSecretSet(nil, []string{"demo", "API_KEY"}); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(calls(), "s3cret") {
		t.Error("secret value on a kubectl command line")
	}
	if b, _ := os.ReadFile(filepath.Join(fake, "stdin")); !strings.Contains(string(b), `"API_KEY":"czNjcmV0"`) {
		t.Errorf("apply stdin %q, want the value", b)
	}
	if got := lastSubjects(git, origin, "1"); got[0] != "chore: declare API_KEY secrets on demo" {
		t.Errorf("origin head %q", got[0])
	}
	if err := runSecretSet(nil, []string{"demo", "bad-key"}); err == nil {
		t.Error("invalid key accepted")
	}

	writeFile(t, filepath.Join(fake, "kubectl.out"), `{"data":{"API_KEY":"eA==","OLD":"eA=="}}`)
	output = "json"
	t.Cleanup(func() { output = "text" })
	out, err := stdout(t, func() error { return runSecretList(nil, []string{"demo"}) })
	var lst map[string][]string
	if err != nil || json.Unmarshal([]byte(out), &lst) != nil ||
		!slices.Equal(lst["declared"], []string{"API_KEY"}) || !slices.Equal(lst["stored"], []string{"API_KEY", "OLD"}) {
		t.Fatalf("secret list = %s (%v)", out, err)
	}

	if err := runSecretRm(nil, []string{"demo", "API_KEY"}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(calls(), "patch secret demo-secrets --type json") {
		t.Errorf("no json patch of the source secret:\n%s", calls())
	}
	if got := lastSubjects(git, origin, "1"); got[0] != "chore: drop secret API_KEY from demo" {
		t.Errorf("origin head %q", got[0])
	}
}

// yon add on a new repo writes and publishes the service; rerun on the same
// commit is a no-op; a new source commit publishes only the new tag.
func TestAddThenRedeploy(t *testing.T) {
	root, origin, git := testRepo(t)
	_, calls := fakeBins(t)
	src := filepath.Join(t.TempDir(), "hello")
	writeFile(t, filepath.Join(src, "Dockerfile"), "FROM scratch\nEXPOSE 9000\n")
	git(filepath.Dir(src), "init", "-q", "hello")
	git(src, "add", ".")
	git(src, "commit", "-qm", "one")
	tag := strings.TrimSpace(git(src, "rev-parse", "--short", "HEAD"))
	resetAddFlags(t)

	if err := runAdd(nil, []string{src}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(calls(), "docker push localhost:5001/hello:"+tag) {
		t.Errorf("no push of hello:%s:\n%s", tag, calls())
	}
	values := filepath.Join(root, "platforms", "sandbox", "services", "hello", "local", "values.yaml")
	if b, err := os.ReadFile(values); err != nil || !strings.Contains(string(b), "hello:"+tag) {
		t.Fatalf("values.yaml = %q (%v)", b, err)
	}
	if b, _ := os.ReadFile(filepath.Join(filepath.Dir(filepath.Dir(values)), "service.yaml")); !strings.Contains(string(b), "9000") {
		t.Errorf("service.yaml lacks the EXPOSEd port:\n%s", b)
	}
	if got := lastSubjects(git, origin, "1"); got[0] != "feat: add hello service" {
		t.Errorf("origin head %q", got[0])
	}

	if err := runAdd(nil, []string{src}); err != nil {
		t.Fatal(err)
	}
	if n := strings.TrimSpace(git(origin, "rev-list", "--count", "main")); n != "2" {
		t.Errorf("rerun on the same commit made a commit (%s total)", n)
	}

	writeFile(t, filepath.Join(src, "app.txt"), "two\n")
	git(src, "add", ".")
	git(src, "commit", "-qm", "two")
	tag2 := strings.TrimSpace(git(src, "rev-parse", "--short", "HEAD"))
	if err := runAdd(nil, []string{src}); err != nil {
		t.Fatal(err)
	}
	if got := lastSubjects(git, origin, "1"); got[0] != "chore: deploy hello "+tag2 {
		t.Errorf("origin head %q", got[0])
	}
}

func TestAddDryRunWritesNothing(t *testing.T) {
	root, origin, git := testRepo(t)
	_, calls := fakeBins(t)
	src := filepath.Join(t.TempDir(), "hello")
	writeFile(t, filepath.Join(src, "Dockerfile"), "FROM scratch\n")
	resetAddFlags(t)
	addDryRun = true

	out, err := stdout(t, func() error { return runAdd(nil, []string{src}) })
	if err != nil || !strings.Contains(out, "service.yaml") {
		t.Fatalf("dry run = %q (%v)", out, err)
	}
	if calls() != "" {
		t.Errorf("dry run ran tools:\n%s", calls())
	}
	if _, err := os.Stat(filepath.Join(root, "platforms", "sandbox")); !os.IsNotExist(err) {
		t.Error("dry run wrote into the repo")
	}
	if n := strings.TrimSpace(git(origin, "rev-list", "--count", "main")); n != "1" {
		t.Errorf("dry run committed (%s commits)", n)
	}
}

func TestAddRejectsBadInput(t *testing.T) {
	testRepo(t)
	src := t.TempDir()
	writeFile(t, filepath.Join(src, "Dockerfile"), "FROM scratch\n")
	for name, set := range map[string]func(){
		"bad name":        func() { addName = "Bad_Name" },
		"bad secret":      func() { addSecrets = []string{"not-valid"} },
		"missing project": func() { addName = "x"; addProject = "nope" },
	} {
		resetAddFlags(t)
		set()
		if err := runAdd(nil, []string{src}); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func resetAddFlags(t *testing.T) {
	addSecrets, addPostgres, addAuth, addName, addBuildArg, addProject, addDryRun = nil, false, false, "", nil, "", false
	t.Cleanup(func() {
		addSecrets, addPostgres, addAuth, addName, addBuildArg, addProject, addDryRun = nil, false, false, "", nil, "", false
	})
}

// rm deletes the service dir on origin's main (ArgoCD prunes the rest), then its
// source secret, only after the push.
func TestRmPublishesThenDropsSecret(t *testing.T) {
	root, origin, git := testRepo(t)
	fake, calls := fakeBins(t)
	writeFile(t, filepath.Join(fake, "kubectl.out"), `{"items":[]}`)
	svc := filepath.Join(root, "platforms", "sandbox", "services", "demo")
	writeFile(t, filepath.Join(svc, "service.yaml"), "service:\n  name: demo\n")
	git(root, "add", ".")
	git(root, "commit", "-qm", "add demo")
	git(root, "push", "-q", "origin", "main")
	rmYes = true
	t.Cleanup(func() { rmYes = false })

	if err := rmCmd.RunE(rmCmd, []string{"demo"}); err != nil {
		t.Fatal(err)
	}
	if got := lastSubjects(git, origin, "1"); got[0] != "feat: remove demo service" {
		t.Errorf("origin head %q", got[0])
	}
	if out := git(origin, "ls-tree", "-r", "--name-only", "main"); strings.Contains(out, "services/demo") {
		t.Errorf("demo still on origin:\n%s", out)
	}
	if !strings.Contains(calls(), "delete secret demo-secrets --ignore-not-found") {
		t.Errorf("source secret not deleted:\n%s", calls())
	}
}

// An app ArgoCD keeps past the wait: rm still pushes, then says what to delete
// by hand instead of deleting under a live app (yon #317).
func TestRmPrunesTheAppItManaged(t *testing.T) {
	root, _, git := testRepo(t)
	fake, calls := fakeBins(t)
	writeFile(t, filepath.Join(fake, "kubectl.out"), `{"items":[{"metadata":{"name":"services-demo"},
	 "spec":{"source":{"helm":{"valueFiles":["../../platforms/sandbox/services/demo/service.yaml"]}}},
	 "status":{"resources":[{"group":"apps","version":"v1","kind":"Deployment","namespace":"demo","name":"demo"}]}}]}`)
	svc := filepath.Join(root, "platforms", "sandbox", "services", "demo")
	writeFile(t, filepath.Join(svc, "service.yaml"), "service:\n  name: demo\n")
	git(root, "add", ".")
	git(root, "commit", "-qm", "add demo")
	git(root, "push", "-q", "origin", "main")
	rmYes, pruneWait, pruneEvery = true, 0, 0
	t.Cleanup(func() { rmYes, pruneWait, pruneEvery = false, 5*time.Minute, 5*time.Second })

	err := rmCmd.RunE(rmCmd, []string{"demo"})
	if err == nil || !strings.Contains(err.Error(), "kubectl delete Deployment.v1.apps/demo -n demo") {
		t.Fatalf("rm = %v, want the leftover delete", err)
	}
	if !strings.Contains(calls(), "annotate applicationset --all") {
		t.Errorf("appsets not refreshed:\n%s", calls())
	}
}

// The real repo's sandbox renders and lints: the commands, not just Lint.
func TestValidateAndRenderSandbox(t *testing.T) {
	if _, err := exec.LookPath("helm"); err != nil {
		t.Skip("needs helm")
	}
	t.Setenv("YON_TARGET", "kind")
	t.Chdir("../../..")
	out, err := stdout(t, func() error { return validateCmd.RunE(validateCmd, []string{"platforms/sandbox/"}) })
	if err != nil || !strings.Contains(out, "services ok") {
		t.Fatalf("validate sandbox = %q (%v)", out, err)
	}
	renderProject = "team-alpha"
	t.Cleanup(func() { renderProject = "" })
	out, err = stdout(t, func() error { return renderCmd.RunE(renderCmd, []string{"web"}) })
	if err != nil || !strings.Contains(out, "kind: Deployment") {
		t.Fatalf("render team-alpha web = %.300q (%v)", out, err)
	}
}

func TestConfirmOnlyYes(t *testing.T) {
	for in, want := range map[string]bool{"y\n": true, "YES\n": true, "n\n": false, "\n": false, "yep\n": false} {
		r, w, _ := os.Pipe()
		w.WriteString(in)
		w.Close()
		old := os.Stdin
		os.Stdin = r
		got, _ := stdout(t, func() error {
			if confirm("go") != want {
				t.Errorf("confirm(%q) != %v", in, want)
			}
			return nil
		})
		os.Stdin = old
		if !strings.Contains(got, "go? [y/N]") {
			t.Errorf("prompt %q", got)
		}
	}
}

// A repo's compose Postgres becomes postgres: true, and its .env.example keys
// become secrets when they have a value; one without is skipped, not fatal
// (a UI deploy Job has no terminal to ask on).
func TestAddDetectsComposePostgresAndEnvExample(t *testing.T) {
	root, _, git := testRepo(t)
	fake, _ := fakeBins(t)
	src := filepath.Join(t.TempDir(), "shop")
	writeFile(t, filepath.Join(src, "Dockerfile"), "FROM scratch\n")
	writeFile(t, filepath.Join(src, "compose.yaml"), "services:\n  db:\n    image: postgres:17\n")
	writeFile(t, filepath.Join(src, ".env.example"), "OPENAI_API_KEY=\nSTRIPE_KEY=\nDATABASE_URL=postgres://x\n")
	git(filepath.Dir(src), "init", "-q", "shop")
	git(src, "add", ".")
	git(src, "commit", "-qm", "one")
	resetAddFlags(t)
	t.Setenv("YON_SECRET_OPENAI_API_KEY", "sk-test")
	r, w, _ := os.Pipe()
	w.Close()
	old := os.Stdin
	os.Stdin = r
	t.Cleanup(func() { os.Stdin = old })

	if _, err := stdout(t, func() error { return runAdd(nil, []string{src}) }); err != nil {
		t.Fatal(err)
	}
	y, _ := os.ReadFile(filepath.Join(root, "platforms", "sandbox", "services", "shop", "service.yaml"))
	if !strings.Contains(string(y), "postgres: true") || !strings.Contains(string(y), "OPENAI_API_KEY") ||
		strings.Contains(string(y), "STRIPE_KEY") || strings.Contains(string(y), "- DATABASE_URL") {
		t.Errorf("service.yaml:\n%s", y)
	}
	if b, _ := os.ReadFile(filepath.Join(fake, "stdin")); !strings.Contains(string(b), `"OPENAI_API_KEY":"c2stdGVzdA=="`) {
		t.Errorf("secret apply stdin %q", b)
	}
}

// The UI's New project Job runs `yon project create --no-wait`: write and push,
// then exit. No cluster calls (waiting, kubeconfig): the Job's SA can't make them.
func TestProjectCreateNoWait(t *testing.T) {
	_, origin, git := testRepo(t)
	projectNoWait, projectPlatform = true, "sandbox"
	t.Cleanup(func() { projectNoWait, projectPlatform = false, "" })
	if err := runProjectCreate(projectCreateCmd, []string{"alpha"}); err != nil {
		t.Fatal(err)
	}
	if got := lastSubjects(git, origin, "1"); got[0] != "feat: add alpha project" {
		t.Fatalf("origin log %v, want the project commit", got)
	}
}
