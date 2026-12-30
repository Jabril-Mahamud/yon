package cmd

import (
	"fmt"
	"os"

	"github.com/spf13/cobra"

	"github.com/Jabril-Mahamud/yon/cmd/yon/internal"
)

var rootCmd = &cobra.Command{
	Use:   "yon",
	Short: "Deploy full-stack apps to your own Kubernetes: a Kind sandbox, k3s or a server, your own or rented",
	// Errors are printed once by Execute; cobra's usage dump buries them.
	SilenceUsage:  true,
	SilenceErrors: true,
}

// output is -o: text for people, json for scripts (same shape `yon serve` returns).
var output string

func init() {
	rootCmd.PersistentFlags().StringVarP(&output, "output", "o", "text", "output format: text or json")
	rootCmd.PersistentPreRunE = func(cmd *cobra.Command, args []string) error {
		if output != "text" && output != "json" {
			return fmt.Errorf("unknown output %q (text or json)", output)
		}
		return internal.CheckSite()
	}
}

// Execute runs the CLI and exits 1 on any error.
func Execute() {
	if err := rootCmd.Execute(); err != nil {
		fmt.Fprintln(os.Stderr, "yon:", err)
		os.Exit(1)
	}
}
