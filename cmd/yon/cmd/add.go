package cmd

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"github.com/spf13/cobra"

	"github.com/Jabril-Mahamud/yon/cmd/yon/internal"
)

var (
	addSecrets  []string
	addPostgres bool
	addAuth     bool
	addName     string
	addBuildArg []string
	addProject  string
	addPlatform string
	addDryRun   bool
)

var addCmd = &cobra.Command{
	Use:   "add <repo-or-path>",
	Short: "Build a repo (Dockerfile or auto-detected), push it to the YON registry and deploy it as a service",
	Long: `Build a repo (Dockerfile or auto-detected), push it to the YON registry and deploy it as a service.

Images are tagged with the source's commit sha. Rerunning on an existing
service rebuilds, and commits the new tag to main if the source moved, so
ArgoCD rolls the pods. Pass --secret again to recreate secrets on a fresh cluster.
A service another site already runs gets this site's values.yaml only; its
service.yaml is shared and stays as it is.`,
	Args: cobra.ExactArgs(1),
	RunE: runAdd,
}

func init() {
	addCmd.Flags().StringArrayVar(&addSecrets, "secret", nil, "secret env var the service needs (repeatable); value is prompted")
	addCmd.Flags().BoolVar(&addPostgres, "postgres", false, "provision a Postgres database for the service")
	addCmd.Flags().BoolVar(&addAuth, "auth", false, "register a Keycloak OIDC client and inject OIDC_* env")
	addCmd.Flags().StringVar(&addName, "name", "", "service name (default: from the repo name)")
	addCmd.Flags().StringArrayVar(&addBuildArg, "build-arg", nil, "docker build arg, [component:]KEY=VALUE (repeatable), e.g. frontend:NEXT_PUBLIC_API_URL=/api")
	addCmd.Flags().StringVar(&addProject, "project", "", "deploy into this project (default: $YON_PROJECT, then `yon config` project)")
	addCmd.Flags().StringVar(&addPlatform, "platform", "", "write under platforms/<platform> (k3s; default: the project's platform, else yon)")
	addCmd.Flags().BoolVar(&addDryRun, "dry-run", false, "print the files YON would write; no build, no secrets, no commit")
	rootCmd.AddCommand(addCmd)
}

func runAdd(cmd *cobra.Command, args []string) error {
	root, err := internal.RepoRoot()
	if err != nil {
		return err
	}
	if !addDryRun {
		if err := checkBuild(); err != nil {
			return err
		}
	}
	src, cleanup, err := source(args[0])
	if err != nil {
		return err
	}
	defer cleanup()

	svc, err := describe(args[0], src)
	if err != nil {
		return err
	}
	if svc.Platform, err = internal.ResolvePlatform(root, addPlatform, svc.Project); err != nil {
		return err
	}
	if svc.Project != "" {
		if _, err := os.Stat(filepath.Join(root, internal.PlatformDir(svc.Platform, "projects", svc.Project))); err != nil {
			return fmt.Errorf("no project %s in platform %s: `yon project create %s --platform %s` first", svc.Project, svc.Platform, svc.Project, svc.Platform)
		}
	}
	dir := svc.Dir()
	_, statErr := os.Stat(filepath.Join(root, dir))
	shared := statErr == nil // this site or another has it
	_, statErr = os.Stat(internal.SiteValues(filepath.Join(root, dir)))
	exists := statErr == nil
	// New services only: a redeploy doesn't rewrite service.yaml, so a key
	// found now would never be declared.
	var optional []string
	write, msg, published := newService, "feat: add "+svc.Name+" service", dir
	switch {
	case exists:
	case shared:
		if err := joinSite(&svc, filepath.Join(root, dir, "service.yaml")); err != nil {
			return err
		}
		write, msg, published = internal.WriteSite, msg+" to site "+internal.Site(), filepath.Dir(internal.SiteValues(dir))
	default:
		if err := internal.FreeID(root, svc.ID()); err != nil {
			return err
		}
		optional = detect(&svc, src)
	}
	if addDryRun {
		svc.Secrets = append(svc.Secrets, optional...)
		return dryRun(svc, dir, exists, write)
	}
	// Unchanged source: no build, no commit. Not with --secret: that rerun restores secrets.
	if exists && len(addSecrets) == 0 {
		if done, err := internal.HasImageRefs(internal.SiteValues(filepath.Join(root, dir)), imageRefs(svc)); err != nil || done {
			if done {
				fmt.Printf("service %s already runs %s\n", svc.Name, svc.Tag)
			}
			return err
		}
	}
	// Both paths commit: a new service, or a rebuild's new image tag.
	if err := internal.OnMain(root); err != nil {
		return err
	}
	refs, err := buildWithSecrets(&svc, src, optional)
	if err != nil {
		return err
	}
	if exists {
		return redeploy(root, dir, svc, refs)
	}
	if err := write(root, svc); err != nil {
		return err
	}
	// Before the push, so OIDC_CLIENT_SECRET is there when ESO first syncs.
	if svc.Auth && internal.Target() != "server" {
		if err := internal.AppClients(root, dir); err != nil {
			return err
		}
	}
	if err := internal.Publish(root, published, msg); err != nil {
		return err
	}
	fmt.Printf("service %s deploying, run `yon status` to check status\n", svc.Name)
	if svc.Auth && internal.Target() == "server" {
		fmt.Println("it has a login: its pods wait until `yon up`, in the YON checkout, registers it with this site's Keycloak")
	}
	return nil
}

func newService(root string, svc internal.Service) error {
	_, err := internal.WriteService(root, svc)
	return err
}

// joinSite readies svc to run at this site too. The shared service.yaml says what
// it needs, not this run's flags, and this cluster has none of its secrets yet.
func joinSite(svc *internal.Service, serviceYAML string) error {
	b, err := os.ReadFile(serviceYAML)
	if err != nil {
		return err
	}
	y := string(b)
	svc.Auth = internal.ServiceKey(y, "auth") == "true"
	// A server registers the login on its next yon up, which runAdd says
	if err := checkAuth(svc.Auth); err != nil && internal.Target() != "server" {
		return err
	}
	containers := []string{"app"}
	if len(svc.Components) > 0 {
		containers = nil
		for _, c := range svc.Components {
			containers = append(containers, c.Name)
		}
	}
	for _, c := range containers {
		if !regexp.MustCompile(`(?m)^ +` + c + `:`).MatchString(y) {
			return fmt.Errorf("the repo builds %q, but %s has no such container", c, serviceYAML)
		}
	}
	if internal.ServiceKey(y, "secretsFrom") != "" {
		return nil // another service's secrets
	}
	for _, k := range internal.DeclaredSecrets(y) {
		// app-clients.sh writes OIDC_CLIENT_SECRET
		if !slices.Contains(svc.Secrets, k) && !(svc.Auth && k == "OIDC_CLIENT_SECRET") {
			svc.Secrets = append(svc.Secrets, k)
		}
	}
	return nil
}

// redeploy points an existing service at the images just pushed. Same tag
// (source unchanged, e.g. rerun after yon up to restore secrets) = no commit.
func redeploy(root, dir string, svc internal.Service, refs map[string]string) error {
	changed, err := internal.SetImageRefs(internal.SiteValues(filepath.Join(root, dir)), refs, legacyPrefix(svc))
	if err != nil {
		return err
	}
	if !changed {
		fmt.Printf("service %s already runs %s\n", svc.Name, svc.Tag)
		return nil
	}
	if err := internal.Publish(root, dir, "chore: deploy "+svc.Name+" "+svc.Tag); err != nil {
		return err
	}
	fmt.Printf("service %s rolling out %s, run `yon status` to check status\n", svc.Name, svc.Tag)
	return nil
}

// legacyPrefix is what ID adds over the bare name: a project service's images
// were unprefixed if it was added before the move into the project.
func legacyPrefix(svc internal.Service) string {
	if svc.Project == "" {
		return ""
	}
	return svc.Project + "-"
}

// buildWithSecrets adds the optional keys that got a value to svc.Secrets.
func buildWithSecrets(svc *internal.Service, src string, optional []string) (map[string]string, error) {
	// Prompt before the slow build so nobody has to babysit it.
	values, err := internal.PromptSecrets(svc.Secrets)
	if err != nil {
		return nil, err
	}
	kept, more, err := internal.PromptOptional(optional)
	if err != nil {
		return nil, err
	}
	svc.Secrets, values = append(svc.Secrets, kept...), append(values, more...)
	refs, err := build(*svc, src)
	if err != nil || len(svc.Secrets) == 0 {
		return refs, err
	}
	return refs, internal.SetSecrets(svc.ID(), svc.Secrets, values)
}

// detect fills in what the repo says it needs: a database when its compose
// file runs Postgres, and the .env.example keys not already passed with --secret.
func detect(svc *internal.Service, src string) []string {
	if f, ok := internal.ComposeHasPostgres(src); ok && !svc.Postgres {
		svc.Postgres = true
		fmt.Printf("%s runs postgres: the service gets a database (DATABASE_URL, PG*)\n", f)
	}
	dirs := []string{src}
	for _, c := range svc.Components {
		dirs = append(dirs, c.Dir)
	}
	var keys []string
	for _, k := range internal.DetectSecrets(dirs, svc.Postgres, svc.Auth) {
		if !slices.Contains(svc.Secrets, k) {
			keys = append(keys, k)
		}
	}
	if len(keys) > 0 {
		fmt.Printf("secrets from .env.example, optional (no value skips): %s\n", strings.Join(keys, " "))
	}
	return keys
}

// source returns a local directory for the repo, cloning remotes.
func source(arg string) (string, func(), error) {
	if !internal.IsRemote(arg) {
		return arg, func() {}, nil
	}
	dir, err := internal.Clone(arg)
	if err != nil {
		return "", nil, err
	}
	return dir, func() { os.RemoveAll(dir) }, nil
}

// build pushes one image per component, or one for the whole repo, and
// returns image name -> ref.
func build(svc internal.Service, src string) (map[string]string, error) {
	args, err := internal.ParseBuildArgs(addBuildArg)
	if err != nil {
		return nil, err
	}
	refs := imageRefs(svc)
	if len(svc.Components) == 0 {
		return refs, internal.BuildAndPush(refs[svc.ID()], src, args[""])
	}
	known := map[string]bool{}
	var names []string
	for _, c := range svc.Components {
		known[c.Name] = true
		names = append(names, c.Name)
	}
	for comp := range args {
		if !known[comp] {
			return nil, fmt.Errorf("--build-arg for %q, but the components are %v", comp, names)
		}
	}
	for _, c := range svc.Components {
		if err := internal.BuildAndPush(refs[svc.ID()+"-"+c.Name], c.Dir, args[c.Name]); err != nil {
			return nil, err
		}
	}
	return refs, nil
}

// imageRefs is image name -> ref for what build pushes: one image for the
// repo, or one per component.
func imageRefs(svc internal.Service) map[string]string {
	if len(svc.Components) == 0 {
		return map[string]string{svc.ID(): internal.ImageRef(svc.ID(), svc.Tag)}
	}
	refs := map[string]string{}
	for _, c := range svc.Components {
		refs[svc.ID()+"-"+c.Name] = internal.ImageRef(svc.ID()+"-"+c.Name, svc.Tag)
	}
	return refs
}

func describe(arg, src string) (internal.Service, error) {
	name, err := internal.NameFrom(arg)
	if addName != "" {
		name, err = addName, nil
		if !internal.ValidName(name) {
			err = fmt.Errorf("%q isn't a valid service name (lowercase letters, digits, dashes)", name)
		}
	}
	if err != nil {
		return internal.Service{}, err
	}
	// Fail before the build.
	if err := checkAuth(addAuth); err != nil {
		return internal.Service{}, err
	}
	port, err := internal.DetectPort(src)
	if err != nil {
		return internal.Service{}, err
	}
	// No root Dockerfile: a monorepo (frontend/ + backend/) or a Railpack build.
	var comps []internal.Component
	if !internal.HasDockerfile(src) {
		if comps, err = internal.FindComponents(src); err != nil {
			return internal.Service{}, err
		}
	}
	for _, k := range addSecrets {
		if !internal.ValidSecretKey(k) {
			return internal.Service{}, fmt.Errorf("secret %q isn't a valid env var name", k)
		}
	}
	return internal.Service{Name: name, Port: port, Tag: internal.ImageTag(src), Postgres: addPostgres, Auth: addAuth, Secrets: addSecrets, Components: comps, Project: internal.Project(addProject)}, nil
}

// dryRun writes the service into a scratch dir and prints it: what yon add
// would commit, minus the image tag a real build would produce.
func dryRun(svc internal.Service, dir string, exists bool, write func(string, internal.Service) error) error {
	if exists {
		fmt.Printf("%s exists: yon add would rebuild and point %s/values.yaml at tag %s\n", dir, internal.Site(), svc.Tag)
		return nil
	}
	tmp, err := os.MkdirTemp("", "yon-dry-run-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmp)
	if err := write(tmp, svc); err != nil {
		return err
	}
	return filepath.WalkDir(tmp, func(p string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		body, err := os.ReadFile(p)
		rel, _ := filepath.Rel(tmp, p)
		fmt.Printf("--- %s\n%s\n", rel, body)
		return err
	})
}

// checkBuild: a server pulls from its own registry, which takes pushes from its own
// buildkitd only. Built here, the image would never reach it.
// shortcut: no CLI builds for a server; port-forward its buildkitd, with the client
// certificate, when the UI (GitHub repos only) isn't enough.
func checkBuild() error {
	if internal.Target() == "server" && os.Getenv("YON_BUILDKIT") == "" {
		return fmt.Errorf("a server builds its own images: deploy the repo from https://yon.%s instead", internal.ServerDomain())
	}
	return nil
}

// checkAuth: the chart refuses auth on k3s's plain-http *.home hosts, and a business's
// repo has no app-clients.sh to register a login with.
func checkAuth(auth bool) error {
	if auth && internal.Target() == "k3s" {
		return fmt.Errorf("--auth needs TLS, and k3s services are plain http on <name>.home")
	}
	if auth && internal.Target() == "server" {
		return fmt.Errorf("--auth can't register a login from here: add it without, set `auth: true` and the secret OIDC_CLIENT_SECRET in its service.yaml, push, then run `yon up` in the YON checkout")
	}
	return nil
}
