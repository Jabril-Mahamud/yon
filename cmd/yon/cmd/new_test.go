package cmd

import (
	"strings"
	"testing"
)

// Problem: on k3s, yon new scaffolded and committed the app, then yon add
// refused --auth (default true): a half-made directory and a failed deploy.
// Fix: --auth defaults to false on k3s, and an explicit --auth fails before
// anything is written. RepoRoot isn't reached, so no directory can exist.
func TestNewAuthOnK3sFailsBeforeScaffold(t *testing.T) {
	t.Setenv("YON_TARGET", "k3s")
	newCmd.Flags().Lookup("auth").Changed = false // cobra keeps it across Execute calls
	t.Chdir(t.TempDir())                          // not a YON repo: getting past the guard would error differently
	rootCmd.SetArgs([]string{"new", "demo", "--auth"})
	err := rootCmd.Execute()
	if err == nil || !strings.Contains(err.Error(), "--auth needs TLS") {
		t.Fatalf("yon new --auth on k3s = %v, want the TLS error", err)
	}
}

func TestNewDefaultsAuthOffOnK3s(t *testing.T) {
	t.Setenv("YON_TARGET", "k3s")
	newCmd.Flags().Lookup("auth").Changed = false // cobra keeps it across Execute calls
	t.Chdir(t.TempDir())
	rootCmd.SetArgs([]string{"new", "demo"})
	err := rootCmd.Execute()
	if err == nil || !strings.Contains(err.Error(), "inside the YON repo") || newAuth {
		t.Fatalf("yon new on k3s = %v (auth %v), want auth off and the repo-root error", err, newAuth)
	}
}
