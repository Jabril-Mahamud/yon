package internal

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestWriteProject(t *testing.T) {
	dir, err := WriteProject(t.TempDir(), "sandbox", "team-gamma")
	if err != nil {
		t.Fatal(err)
	}
	body, _ := os.ReadFile(filepath.Join(dir, "project.yaml"))
	if !strings.Contains(string(body), "project:\n  name: team-gamma\n") {
		t.Errorf("project.yaml = %q; want project.name team-gamma", body)
	}
}

func TestWriteProjectRejectsInvalidName(t *testing.T) {
	if _, err := WriteProject(t.TempDir(), "sandbox", "Team_Gamma"); err == nil {
		t.Error("want error for name that isn't a DNS label")
	}
}

func TestWriteProjectRefusesExisting(t *testing.T) {
	root := t.TempDir()
	if _, err := WriteProject(root, DefaultPlatform(), "team-gamma"); err != nil {
		t.Fatal(err)
	}
	if _, err := WriteProject(root, DefaultPlatform(), "team-gamma"); err == nil {
		t.Error("want error when the project already exists")
	}
}

// Namespace and the k3s app name come from the project name alone, so a
// second platform can't reuse it.
func TestWriteProjectRefusesNameInOtherPlatform(t *testing.T) {
	root := t.TempDir()
	if _, err := WriteProject(root, "yon", "ops"); err != nil {
		t.Fatal(err)
	}
	_, err := WriteProject(root, "media", "ops")
	if err == nil || !strings.Contains(err.Error(), filepath.Join("platforms", "yon", "projects", "ops")) {
		t.Errorf("err = %v; want error naming platforms/yon/projects/ops", err)
	}
}

func TestKubeconfig(t *testing.T) {
	out := Kubeconfig("team-gamma", "https://127.0.0.1:6443", "Q0E=", Issuer, "/home/x/.config/yon/ca/ca.crt")
	for _, want := range []string{
		"server: https://127.0.0.1:6443",
		"certificate-authority-data: Q0E=",
		// A Keycloak login via kubelogin, not a stored token: the file holds no secret.
		"command: kubelogin",
		"- --oidc-issuer-url=https://keycloak.yon.localhost/realms/yon",
		"- --oidc-client-id=kubernetes",
		"- --certificate-authority=/home/x/.config/yon/ca/ca.crt",
		// Default namespace: plain `kubectl get pods` lands in the project's own.
		"namespace: team-gamma",
		"current-context: yon-team-gamma",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("kubeconfig missing %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, "token:") {
		t.Errorf("kubeconfig must not carry a token:\n%s", out)
	}
}

// Server: its own Keycloak behind a Let's Encrypt cert, so no local CA flag.
func TestProjectIssuerServer(t *testing.T) {
	t.Setenv("YON_TARGET", "server")
	t.Setenv("YON_DOMAIN", "acme.example")
	issuer, ca := projectIssuer()
	if issuer != "https://keycloak.acme.example/realms/yon" || ca != "" {
		t.Errorf("projectIssuer() = %q, %q; want the server issuer and no CA", issuer, ca)
	}
	out := Kubeconfig("shop", "https://100.64.0.9:6443", "Q0E=", issuer, ca)
	if !strings.Contains(out, "--oidc-issuer-url=https://keycloak.acme.example/realms/yon") || strings.Contains(out, "--certificate-authority") {
		t.Errorf("server kubeconfig:\n%s", out)
	}
}

// A server with its own CA: kubelogin has to be told about it, as on Kind.
func TestProjectIssuerServerLocalCA(t *testing.T) {
	t.Setenv("YON_TARGET", "server")
	t.Setenv("YON_DOMAIN", "acme.example")
	t.Setenv("YON_ISSUER", "yon-ca")
	if _, ca := projectIssuer(); ca != filepath.Join(Home(), "ca", "ca.crt") {
		t.Errorf("projectIssuer() CA = %q, want the local CA", ca)
	}
}
