package cmd

import (
	"fmt"
	"slices"
	"strings"

	"github.com/spf13/cobra"

	"github.com/Jabril-Mahamud/yon/cmd/yon/internal"
)

var configCmd = &cobra.Command{
	Use:   "config",
	Short: "Sticky CLI settings in $YON_HOME: target (kind, k3s or server), project (default --project)",
}

func init() {
	configCmd.AddCommand(
		&cobra.Command{
			Use: "get [key]", Short: "Print one setting, or all", Args: cobra.MaximumNArgs(1),
			RunE: func(cmd *cobra.Command, args []string) error {
				if len(args) == 1 {
					// Only known keys: $YON_HOME also holds github-token.
					if !slices.Contains(internal.ConfigKeys, args[0]) {
						return fmt.Errorf("unknown key %q (%s)", args[0], strings.Join(internal.ConfigKeys, ", "))
					}
					fmt.Println(internal.Config(args[0]))
					return nil
				}
				for _, k := range internal.ConfigKeys {
					fmt.Printf("%s=%s\n", k, internal.Config(k))
				}
				return nil
			},
		},
		&cobra.Command{
			Use: "set <key> <value>", Short: "Write a setting", Args: cobra.ExactArgs(2),
			RunE: func(cmd *cobra.Command, args []string) error { return internal.SetConfig(args[0], args[1]) },
		},
		&cobra.Command{
			Use: "unset <key>", Short: "Clear a setting", Args: cobra.ExactArgs(1),
			RunE: func(cmd *cobra.Command, args []string) error { return internal.SetConfig(args[0], "") },
		},
	)
	rootCmd.AddCommand(configCmd)
}
