package cmd

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"text/tabwriter"

	"github.com/spf13/cobra"

	"github.com/Jabril-Mahamud/yon/cmd/yon/internal"
)

var projectCmd = &cobra.Command{
	Use:   "project",
	Short: "Manage projects: isolated namespaces with RBAC, quotas and network policies",
}

var projectCreateCmd = &cobra.Command{
	Use:   "create <name>",
	Short: "Create a project and write its kubeconfig (Keycloak login, group RBAC)",
	Args:  cobra.ExactArgs(1),
	RunE:  runProjectCreate,
}

var projectListCmd = &cobra.Command{
	Use:     "list",
	Aliases: []string{"ls"},
	Short:   "List projects with their service count and fullest quota",
	Args:    cobra.NoArgs,
	RunE:    runProjectList,
}

var (
	projectRmYes    bool
	projectPlatform string
	projectNoWait   bool
)

var projectRmCmd = &cobra.Command{
	Use:   "rm <name>",
	Short: "Delete an empty project: removes it from main, then its namespace, RBAC, quota and AppProject",
	Args:  cobra.ExactArgs(1),
	RunE:  runProjectRm,
}

func init() {
	projectRmCmd.Flags().BoolVarP(&projectRmYes, "yes", "y", false, "don't ask")
	projectCreateCmd.Flags().BoolVar(&projectNoWait, "no-wait", false, "write and push only: no wait for the namespace, no kubeconfig (the UI's Job)")
	projectCreateCmd.Flags().StringVar(&projectPlatform, "platform", "", "write under platforms/<platform> (k3s; default: the platform already holding it, else a new one named after the project)")
	projectCmd.AddCommand(projectCreateCmd, projectListCmd, projectRmCmd)
	rootCmd.AddCommand(projectCmd)
}

func runProjectCreate(cmd *cobra.Command, args []string) error {
	name := args[0]
	root, err := internal.RepoRoot()
	if err != nil {
		return err
	}
	platform, err := internal.ResolvePlatform(root, projectPlatform, name)
	if err != nil {
		return err
	}
	if err := ensureProject(root, platform, name); err != nil {
		return err
	}
	if projectNoWait {
		fmt.Printf("project %s pushed: ArgoCD creates its namespace, RBAC and quota\n", name)
		return nil
	}
	if err := internal.WaitForProject(name); err != nil {
		return err
	}
	cfg, err := internal.ProjectKubeconfig(name)
	if err != nil {
		return err
	}
	// *.kubeconfig stays gitignored: it names this cluster's server and CA.
	path := filepath.Join(root, name+".kubeconfig")
	if err := os.WriteFile(path, []byte(cfg), 0o600); err != nil {
		return err
	}
	fmt.Printf("project %s ready; members of the %s Keycloak group log in with:\n  export KUBECONFIG=%s\n", name, name, path)
	return nil
}

// ensureProject writes and pushes the project's dir unless it's already there.
func ensureProject(root, platform, name string) error {
	dir := internal.PlatformDir(platform, "projects", name)
	if _, err := os.Stat(filepath.Join(root, dir)); err == nil {
		fmt.Printf("project %s exists, refreshing its kubeconfig\n", name)
		return nil
	}
	if err := internal.OnMain(root); err != nil {
		return err
	}
	if _, err := internal.WriteProject(root, platform, name); err != nil {
		return err
	}
	return internal.Publish(root, dir, "feat: add "+name+" project")
}

func runProjectList(cmd *cobra.Command, args []string) error {
	root, err := internal.RepoRoot()
	if err != nil {
		return err
	}
	dirs := internal.ProjectFiles(root)
	raw, err := internal.KubectlOutput("get", "resourcequota", "-A", "-o", "json")
	if err != nil {
		return err
	}
	peaks, err := internal.QuotaPeaks([]byte(raw))
	if err != nil {
		return err
	}
	var projects []internal.ProjectView
	for _, f := range dirs {
		name := filepath.Base(filepath.Dir(f))
		svcs, _ := filepath.Glob(filepath.Join(root, filepath.Dir(f), "services", "*", "service.yaml"))
		tv := peaks[name]
		svcs = slices.DeleteFunc(svcs, func(f string) bool { return internal.Elsewhere(filepath.Dir(f)) })
		tv.Name, tv.Services = name, len(svcs)
		projects = append(projects, tv)
	}
	if output == "json" {
		return internal.WriteJSON(os.Stdout, projects)
	}
	w := tabwriter.NewWriter(os.Stdout, 0, 4, 2, ' ', 0)
	fmt.Fprintln(w, "PROJECT\tSERVICES\tFULLEST QUOTA\tFLAGS")
	for _, t := range projects {
		quota := "-"
		if t.Peak != "" {
			quota = fmt.Sprintf("%s %.0f%%", t.Peak, t.PeakUse*100)
		}
		flags := "-"
		if len(t.Flags) > 0 {
			flags = t.Flags[0].Reason
		}
		fmt.Fprintf(w, "%s\t%d\t%s\t%s\n", t.Name, t.Services, quota, flags)
	}
	return w.Flush()
}

// runProjectRm refuses a project with services: rm them first, so deleting a
// project never takes databases down as a side effect.
func runProjectRm(cmd *cobra.Command, args []string) error {
	name := args[0]
	root, err := freshMain()
	if err != nil {
		return err
	}
	platform, err := internal.ResolvePlatform(root, "", name)
	if err != nil {
		return err
	}
	dir := internal.PlatformDir(platform, "projects", name)
	if _, err := os.Stat(filepath.Join(root, dir, "project.yaml")); err != nil {
		return fmt.Errorf("no project at %s", dir)
	}
	if svcs, _ := filepath.Glob(filepath.Join(root, dir, "services", "*")); len(svcs) > 0 {
		return fmt.Errorf("project %s still has %d services: `yon rm <svc> --project %s` them first", name, len(svcs), name)
	}
	if !projectRmYes && !confirm("delete project "+name+" ("+dir+")") {
		return fmt.Errorf("aborted")
	}
	prune, err := pruneAfterPush(filepath.Join(dir, "project.yaml"))
	if err != nil {
		return err
	}
	if err := os.RemoveAll(filepath.Join(root, dir)); err != nil {
		return err
	}
	if err := internal.Publish(root, dir, "feat: remove "+name+" project"); err != nil {
		return err
	}
	return prune()
}
