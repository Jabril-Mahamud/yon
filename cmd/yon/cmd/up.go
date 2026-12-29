package cmd

import (
	"github.com/spf13/cobra"

	"github.com/Jabril-Mahamud/yon/cmd/yon/internal"
)

var upTarget string

var upCmd = &cobra.Command{
	Use:   "up",
	Short: "Bring up YON on the target cluster and bootstrap it",
	Args:  cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		root, err := internal.RepoRoot()
		if err != nil {
			return err
		}
		// Sticky: written to $YON_HOME/target, so every later command follows it.
		if upTarget != "" {
			if err := internal.SetTarget(upTarget); err != nil {
				return err
			}
		}
		return internal.Up(root)
	},
}

func init() {
	upCmd.Flags().StringVar(&upTarget, "target", "", "cluster to use from now on: kind, k3s or server (default: keep the current one)")
	rootCmd.AddCommand(upCmd)
}
