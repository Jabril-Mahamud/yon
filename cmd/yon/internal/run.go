package internal

import (
	"cmp"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Run executes a command with the terminal attached, so long steps stream.
func Run(name string, args ...string) error {
	return RunIn("", name, args...)
}

// RunIn is Run with a working directory.
func RunIn(dir, name string, args ...string) error {
	c := exec.Command(name, args...)
	c.Dir = dir
	c.Stdin, c.Stdout, c.Stderr = os.Stdin, os.Stdout, os.Stderr
	if err := c.Run(); err != nil {
		return fmt.Errorf("%s %s: %w", name, strings.Join(args, " "), err)
	}
	return nil
}

// Output executes a command and returns its trimmed stdout.
func Output(name string, args ...string) (string, error) {
	return outputWithStderr(os.Stderr, name, args...)
}

func outputWithStderr(stderr io.Writer, name string, args ...string) (string, error) {
	c := exec.Command(name, args...)
	c.Stderr = stderr
	out, err := c.Output()
	if err != nil {
		return "", fmt.Errorf("%s %s: %w", name, strings.Join(args, " "), err)
	}
	return strings.TrimSpace(string(out)), nil
}

// YonRoot finds the YON repo from the current directory: up runs its scripts.
func YonRoot() (string, error) {
	if root, ok := rootWith(filepath.Join("charts", "yon-service", "Chart.yaml")); ok {
		return root, nil
	}
	return "", fmt.Errorf("run this from inside the YON repo: it needs its scripts/")
}

// RepoRoot finds the repo holding platforms/ from the current directory: a
// business repo (docs/business-template), or on Kind the YON repo.
func RepoRoot() (string, error) {
	if root, err := YonRoot(); err == nil {
		// ArgoCD there never reads platforms/ here: a push would look fine and deploy nothing.
		if Target() == "server" {
			return "", fmt.Errorf("a server's apps live in the business's own repo, not the YON repo: run yon from a checkout of %s", cmp.Or(Config("repo"), "it"))
		}
		return root, nil
	}
	if root, ok := rootWith("platforms"); ok {
		return root, nil
	}
	return "", fmt.Errorf("run yon from inside the YON repo or a business repo")
}

func rootWith(marker string) (string, bool) {
	root, err := outputWithStderr(io.Discard, "git", "rev-parse", "--show-toplevel")
	if err != nil {
		return "", false
	}
	_, err = os.Stat(filepath.Join(root, marker))
	return root, err == nil
}
