package cmd

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/spf13/cobra"

	"github.com/Jabril-Mahamud/yon/cmd/yon/internal"
)

var (
	rmProject string
	rmYes     bool
)

var rmCmd = &cobra.Command{
	Use:   "rm <service>",
	Short: "Delete a service: removes its dir from main, then its workload, ingress, database claim and secrets (the data stays on yon-pg)",
	Args:  cobra.ExactArgs(1),
	RunE: func(cmd *cobra.Command, args []string) error {
		root, ref, err := locate(args[0], rmProject)
		if err != nil {
			return err
		}
		if err := internal.OnMain(root); err != nil {
			return err
		}
		if !rmYes && !confirm(fmt.Sprintf("delete %s (%s): pods, ingress and database claim go too", args[0], ref.Dir)) {
			return fmt.Errorf("aborted")
		}
		prune, err := pruneAfterPush(filepath.Join(ref.Dir, "service.yaml"))
		if err != nil {
			return err
		}
		// Plain delete, not git rm: Publish's `git add <dir>` then stages the removal.
		if err := os.RemoveAll(filepath.Join(root, ref.Dir)); err != nil {
			return err
		}
		if err := internal.Publish(root, ref.Dir, "feat: remove "+args[0]+" service"); err != nil {
			return err
		}
		// After the push: the ExternalSecret goes with the app, so nothing reads it.
		if err := internal.Kubectl("-n", "yon-secrets", "delete", "secret", ref.ID+"-secrets", "--ignore-not-found"); err != nil {
			return err
		}
		return prune()
	},
}

func init() {
	rmCmd.Flags().StringVar(&rmProject, "project", "", "project the service belongs to (default: $YON_PROJECT, then `yon config` project)")
	rmCmd.Flags().BoolVarP(&rmYes, "yes", "y", false, "don't ask")
	rootCmd.AddCommand(rmCmd)
}

// confirm asks on the terminal; anything but y/yes is no.
func confirm(prompt string) bool {
	fmt.Printf("%s? [y/N] ", prompt)
	line, _ := bufio.NewReader(os.Stdin).ReadString('\n')
	a := strings.ToLower(strings.TrimSpace(line))
	return a == "y" || a == "yes"
}

// pruneWait is how long rm waits for ArgoCD to drop the app; tests shorten it.
var pruneWait, pruneEvery = 5 * time.Minute, 5 * time.Second

// pruneAfterPush snapshots what valuesFile's Application manages and returns
// the cleanup to run once the removal is pushed. The appsets keep resources
// when an app goes (yon #317), so rm deletes them itself.
func pruneAfterPush(valuesFile string) (func() error, error) {
	app, res, err := internal.ManagedBy(internal.KubectlBytes, valuesFile)
	if err != nil {
		return nil, err
	}
	return func() error {
		if app == "" {
			return nil // never synced: nothing running
		}
		fmt.Printf("waiting for ArgoCD to drop %s, then deleting its %d resources\n", app, len(res))
		return internal.PruneApp(internal.KubectlBytes, app, res, pruneWait, pruneEvery)
	}, nil
}
