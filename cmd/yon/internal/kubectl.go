package internal

import (
	"bytes"
	"fmt"
	"os"
	"os/exec"
	"strings"
)

// Kubectl runs kubectl against the YON cluster.
func Kubectl(args ...string) error {
	return Run("kubectl", ctxArgs(args...)...)
}

// KubectlOutput is Kubectl with captured stdout.
func KubectlOutput(args ...string) (string, error) {
	return Output("kubectl", ctxArgs(args...)...)
}

// KubectlStdin is KubectlOutput with stdin, for manifests that carry secret
// values: argv shows in ps, stdin doesn't. stderr goes to the log, not the caller.
func KubectlStdin(stdin []byte, args ...string) ([]byte, error) {
	c := exec.Command("kubectl", ctxArgs(args...)...)
	c.Stdin, c.Stderr = bytes.NewReader(stdin), os.Stderr
	out, err := c.Output()
	if err != nil {
		return nil, fmt.Errorf("kubectl %s: %w", strings.Join(args, " "), err)
	}
	return out, nil
}

// CreateSecret writes (or overwrites) the source Secret the chart's
// ExternalSecret reads from. Rendered client-side then applied, so rerunning
// yon add rotates values instead of failing on "already exists".
// Values go in on stdin, not argv, so they don't show up in ps.
func CreateSecret(name string, keys, values []string) error {
	var env strings.Builder
	for i, k := range keys {
		fmt.Fprintf(&env, "%s=%s\n", k, values[i])
	}
	render := exec.Command("kubectl", "-n", "yon-secrets", "create", "secret", "generic",
		name+"-secrets", "--from-env-file=/dev/stdin", "--dry-run=client", "-o", "yaml")
	render.Stdin, render.Stderr = strings.NewReader(env.String()), os.Stderr
	manifest, err := render.Output()
	if err != nil {
		return fmt.Errorf("render secret %s-secrets: %w", name, err)
	}
	// Server-side: a client-side apply copies the values into the
	// last-applied-configuration annotation, which kubectl describe prints
	apply := exec.Command("kubectl", ctxArgs("apply", "--server-side", "--force-conflicts", "-f", "-")...)
	apply.Stdin, apply.Stdout, apply.Stderr = strings.NewReader(string(manifest)), os.Stdout, os.Stderr
	if err := apply.Run(); err != nil {
		return fmt.Errorf("apply secret %s-secrets: %w", name, err)
	}
	return nil
}

func dash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}

// Logs prints a service's Deployment logs; the chart names it after the
// service, in the project's namespace or its own.
func Logs(ns, service, container string, follow bool) error {
	args := []string{"-n", ns, "logs", "deploy/" + service}
	if container != "" {
		args = append(args, "-c", container)
	}
	if follow {
		args = append(args, "-f")
	}
	return Kubectl(args...)
}
