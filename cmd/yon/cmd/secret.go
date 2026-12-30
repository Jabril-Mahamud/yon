package cmd

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"text/tabwriter"

	"github.com/spf13/cobra"

	"github.com/Jabril-Mahamud/yon/cmd/yon/internal"
)

var secretProject string

var secretCmd = &cobra.Command{
	Use:   "secret",
	Short: "Manage a service's secret env vars (values live in the cluster, key names in service.yaml)",
}

var secretSetCmd = &cobra.Command{
	Use:   "set <service> <KEY>...",
	Short: "Set secret values (prompted with echo off, or YON_SECRET_<KEY>); new keys are declared in service.yaml and pushed",
	Args:  cobra.MinimumNArgs(2),
	RunE:  runSecretSet,
}

var secretListCmd = &cobra.Command{
	Use:     "list <service>",
	Aliases: []string{"ls"},
	Short:   "List secret key names: declared in service.yaml vs stored in the cluster. Never values",
	Args:    cobra.ExactArgs(1),
	RunE:    runSecretList,
}

var secretRmCmd = &cobra.Command{
	Use:   "rm <service> <KEY>",
	Short: "Remove a secret key from service.yaml (pushed) and the cluster",
	Args:  cobra.ExactArgs(2),
	RunE:  runSecretRm,
}

func init() {
	secretCmd.PersistentFlags().StringVar(&secretProject, "project", "", "project the service belongs to (default: $YON_PROJECT, then `yon config` project)")
	secretCmd.AddCommand(secretSetCmd, secretListCmd, secretRmCmd)
	rootCmd.AddCommand(secretCmd)
}

func runSecretSet(cmd *cobra.Command, args []string) error {
	root, ref, err := locate(args[0], secretProject)
	if err != nil {
		return err
	}
	keys := args[1:]
	for _, k := range keys {
		if !internal.ValidSecretKey(k) {
			return fmt.Errorf("secret %q isn't a valid env var name", k)
		}
	}
	values, err := internal.PromptSecrets(keys)
	if err != nil {
		return err
	}
	// Store first: once service.yaml declares a key, the ExternalSecret wants it.
	if err := internal.SetSecrets(ref.ID, keys, values); err != nil {
		return err
	}
	changed, err := editServiceYAML(root, ref, func(y string) string { return internal.AddSecretKeys(y, keys) },
		fmt.Sprintf("chore: declare %s secrets on %s", strings.Join(keys, " "), args[0]))
	if others := internal.OtherSites(filepath.Join(root, ref.Dir)); err == nil && changed && len(others) > 0 {
		fmt.Printf("now set %s at %s too: its service.yaml is shared\n", strings.Join(keys, " "), strings.Join(others, ", "))
	}
	if err == nil && !changed {
		fmt.Println("updated; the ExternalSecret refreshes within a minute")
	}
	return err
}

func runSecretList(cmd *cobra.Command, args []string) error {
	root, ref, err := locate(args[0], secretProject)
	if err != nil {
		return err
	}
	y, err := os.ReadFile(filepath.Join(root, ref.Dir, "service.yaml"))
	if err != nil {
		return err
	}
	declared := internal.DeclaredSecrets(string(y))
	stored, err := internal.SecretKeys(ref.ID)
	if err != nil {
		return err
	}
	if output == "json" {
		return internal.WriteJSON(os.Stdout, map[string][]string{"declared": declared, "stored": stored})
	}
	w := tabwriter.NewWriter(os.Stdout, 0, 4, 2, ' ', 0)
	fmt.Fprintln(w, "KEY\tDECLARED\tSTORED")
	for _, k := range union(declared, stored) {
		fmt.Fprintf(w, "%s\t%t\t%t\n", k, slices.Contains(declared, k), slices.Contains(stored, k))
	}
	return w.Flush()
}

func runSecretRm(cmd *cobra.Command, args []string) error {
	if _, err := freshMain(); err != nil {
		return err
	}
	root, ref, err := locate(args[0], secretProject)
	if err != nil {
		return err
	}
	key := args[1]
	y, err := os.ReadFile(filepath.Join(root, ref.Dir, "service.yaml"))
	if err != nil {
		return err
	}
	// service.yaml is every site's: dropping the key would take it from their pods.
	if others := internal.OtherSites(filepath.Join(root, ref.Dir)); len(others) > 0 && slices.Contains(internal.DeclaredSecrets(string(y)), key) {
		return fmt.Errorf("%s also runs at %s with %s: drop it from service.yaml by hand once no site needs it, then rerun this", args[0], strings.Join(others, ", "), key)
	}
	// Undeclare first, so the ExternalSecret stops asking for the key.
	if _, err := editServiceYAML(root, ref, func(y string) string { return internal.RemoveSecretKey(y, key) },
		fmt.Sprintf("chore: drop secret %s from %s", key, args[0])); err != nil {
		return err
	}
	return internal.UnsetSecret(ref.ID, key)
}

// locate finds a service in the repo, project from flag or its defaults.
func locate(name, projectFlag string) (string, internal.ServiceRef, error) {
	root, err := internal.RepoRoot()
	if err != nil {
		return "", internal.ServiceRef{}, err
	}
	ref, err := internal.LocateService(root, name, internal.Project(projectFlag))
	return root, ref, err
}

// editServiceYAML rewrites service.yaml and pushes it to main, if edit changed it.
func editServiceYAML(root string, ref internal.ServiceRef, edit func(string) string, msg string) (bool, error) {
	path := filepath.Join(root, ref.Dir, "service.yaml")
	old, err := os.ReadFile(path)
	if err != nil {
		return false, err
	}
	updated := edit(string(old))
	if updated == string(old) {
		return false, nil
	}
	if err := internal.OnMain(root); err != nil {
		return false, err
	}
	if err := os.WriteFile(path, []byte(updated), 0o644); err != nil {
		return false, err
	}
	return true, internal.Publish(root, filepath.Join(ref.Dir, "service.yaml"), msg)
}

func union(a, b []string) []string {
	out := slices.Clone(a)
	for _, k := range b {
		if !slices.Contains(out, k) {
			out = append(out, k)
		}
	}
	return out
}
