package internal

import (
	"bytes"
	"encoding/json"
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

// createSecret writes the source Secret the chart's ExternalSecret reads from.
// The manifest is built here, not by `kubectl create secret --from-env-file`:
// that splits values on newlines, and fills a bare KEY line from kubectl's own
// environment, which in a deploy Job holds the git push token.
func createSecret(id string, data map[string][]byte) error {
	manifest, err := json.Marshal(map[string]any{
		"apiVersion": "v1", "kind": "Secret",
		"metadata": map[string]string{"name": id + "-secrets", "namespace": "yon-secrets"},
		"data":     data, // []byte marshals as base64
	})
	if err != nil {
		return err
	}
	// Server-side: a client-side apply copies the values into the
	// last-applied-configuration annotation, which kubectl describe prints.
	// On stdin, not argv, so they don't show up in ps.
	apply := exec.Command("kubectl", ctxArgs("apply", "--server-side", "--force-conflicts", "-f", "-")...)
	apply.Stdin, apply.Stdout, apply.Stderr = bytes.NewReader(manifest), os.Stdout, os.Stderr
	if err := apply.Run(); err != nil {
		return fmt.Errorf("apply secret %s-secrets: %w", id, err)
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
