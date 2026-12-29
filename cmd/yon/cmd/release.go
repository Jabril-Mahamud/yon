package cmd

import (
	"fmt"
	"os"
	"path/filepath"
	"text/tabwriter"

	"github.com/spf13/cobra"

	"github.com/Jabril-Mahamud/yon/cmd/yon/internal"
)

var (
	releaseProject string
	deployTag      string
)

var historyCmd = &cobra.Command{
	Use:   "history <service>",
	Short: "List a service's releases (image tag changes on main), newest first",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		_, _, rs, err := releases(args[0])
		if err != nil {
			return err
		}
		if output == "json" {
			return internal.WriteJSON(os.Stdout, rs)
		}
		w := tabwriter.NewWriter(os.Stdout, 0, 4, 2, ' ', 0)
		fmt.Fprintln(w, "TAG\tCOMMIT\tDATE\tAUTHOR\tSUBJECT")
		for _, r := range rs {
			fmt.Fprintf(w, "%s\t%s\t%s\t%s\t%s\n", r.Tag(), r.Commit, r.Date, r.Author, r.Subject)
		}
		return w.Flush()
	},
}

var deployCmd = &cobra.Command{
	Use:   "deploy <service> --tag <tag>",
	Short: "Point a service at an image tag already in the registry and push to main. No rebuild (that's `yon add`)",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		root, ref, rs, err := releases(args[0])
		if err != nil {
			return err
		}
		if len(rs) == 0 {
			return fmt.Errorf("%s has no yon-built images to retag", args[0])
		}
		return release(root, ref, internal.RetagAll(rs[0].Images, deployTag), "chore: deploy "+args[0]+" "+deployTag)
	},
}

var rollbackCmd = &cobra.Command{
	Use:   "rollback <service>",
	Short: "Redeploy the service's previous release (see `yon history`) and push to main",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		root, ref, rs, err := releases(args[0])
		if err != nil {
			return err
		}
		prev, err := internal.Previous(rs)
		if err != nil {
			return err
		}
		return release(root, ref, prev.Images, "chore: rollback "+args[0]+" "+prev.Tag())
	},
}

func init() {
	for _, c := range []*cobra.Command{historyCmd, deployCmd, rollbackCmd} {
		c.Flags().StringVar(&releaseProject, "project", "", "project the service belongs to (default: $YON_PROJECT, then `yon config` project)")
		rootCmd.AddCommand(c)
	}
	deployCmd.Flags().StringVar(&deployTag, "tag", "", "image tag to deploy (a commit sha from `yon history`)")
	deployCmd.MarkFlagRequired("tag")
}

func releases(name string) (string, internal.ServiceRef, []internal.Release, error) {
	root, ref, err := locate(name, releaseProject)
	if err != nil {
		return "", ref, nil, err
	}
	rs, err := internal.History(root, ref.Dir)
	return root, ref, rs, err
}

// release checks the images exist, rewrites local/values.yaml and pushes:
// ArgoCD rolls the pods, same as a rebuild by `yon add`.
func release(root string, ref internal.ServiceRef, images map[string]string, msg string) error {
	if err := internal.OnMain(root); err != nil {
		return err
	}
	if err := internal.CheckPushed(images); err != nil {
		return err
	}
	values := filepath.Join(ref.Dir, "local", "values.yaml")
	changed, err := internal.SetImageRefs(filepath.Join(root, values), internal.RefsFor(images), "")
	if err != nil || !changed {
		if err == nil {
			fmt.Println("already on that release")
		}
		return err
	}
	if err := internal.Publish(root, values, msg); err != nil {
		return err
	}
	fmt.Println("pushed; run `yon status` to watch it roll out")
	return nil
}
