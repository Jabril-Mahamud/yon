package cmd

import (
	"fmt"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"github.com/Jabril-Mahamud/yon/cmd/yon/internal"
)

var renderProject string

var renderCmd = &cobra.Command{
	Use:   "render <service>",
	Short: "Print the manifests ArgoCD applies for a service (helm template, same value files)",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		root, ref, err := locate(args[0], renderProject)
		if err != nil {
			return err
		}
		if err := internal.CheckCharts(root); err != nil {
			return err
		}
		return internal.Run("helm", internal.RenderArgs(root, ref)...)
	},
}

var validateCmd = &cobra.Command{
	Use:   "validate [path]",
	Short: "Lint every service of this site in the repo (or under path): names, secret keys, full chart render",
	Args:  cobra.MaximumNArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		root, err := internal.RepoRoot()
		if err != nil {
			return err
		}
		if err := internal.CheckCharts(root); err != nil {
			return err
		}
		refs, err := internal.AllServices(root)
		if err != nil {
			return err
		}
		failed, n := 0, 0
		for _, ref := range refs {
			if len(args) == 1 && !strings.HasPrefix(ref.Dir, strings.TrimSuffix(args[0], "/")) {
				continue
			}
			if internal.Elsewhere(filepath.Join(root, ref.Dir)) {
				continue
			}
			n++
			if err := internal.Lint(root, ref); err != nil {
				failed++
				fmt.Printf("FAIL %s\n  %s\n", ref.Dir, strings.ReplaceAll(err.Error(), "\n", "\n  "))
			}
		}
		if failed > 0 {
			return fmt.Errorf("%d of %d services failed", failed, n)
		}
		fmt.Printf("%d services ok\n", n)
		return nil
	},
}

func init() {
	renderCmd.Flags().StringVar(&renderProject, "project", "", "project the service belongs to (default: $YON_PROJECT, then `yon config` project)")
	rootCmd.AddCommand(renderCmd, validateCmd)
}
