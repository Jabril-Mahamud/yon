package cmd

import (
	"os"
	"slices"

	"github.com/spf13/cobra"

	"github.com/Jabril-Mahamud/yon/cmd/yon/internal"
)

var statusProject string

var statusCmd = &cobra.Command{
	Use:     "status [service]",
	Aliases: []string{"list"},
	Short:   "Show services per environment (sync, health, tag, URL, attention flags); one service adds its pods",
	Args:    cobra.MaximumNArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		st, err := internal.LoadStatus()
		if err != nil {
			return err
		}
		project := internal.Project(statusProject)
		if len(args) == 0 {
			if output == "json" {
				if project != "" {
					st.Services = slices.DeleteFunc(st.Services, func(s internal.ServiceView) bool { return s.Project != project })
				}
				return internal.WriteJSON(os.Stdout, st)
			}
			internal.WriteStatus(os.Stdout, st, project)
			return nil
		}
		svc, err := internal.FindService(st, args[0], project)
		if err != nil {
			return err
		}
		if output == "json" {
			return internal.WriteJSON(os.Stdout, svc)
		}
		internal.WriteServiceStatus(os.Stdout, svc)
		return nil
	},
}

func init() {
	statusCmd.Flags().StringVar(&statusProject, "project", "", "only this project's services (default: $YON_PROJECT, then `yon config` project)")
	rootCmd.AddCommand(statusCmd)
}
