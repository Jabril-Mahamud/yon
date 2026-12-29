package internal

import (
	"slices"
	"strings"
	"testing"
)

const svcYAML = `service:
  name: demo
  postgres: true
  secrets:
    - OIDC_CLIENT_SECRET
    - API_KEY # from the vendor
  metrics:
    ports: [metrics]
`

func TestSecretSetMerges(t *testing.T) {
	out := AddSecretKeys(svcYAML, []string{"API_KEY", "NEW"})
	if got := DeclaredSecrets(out); !slices.Equal(got, []string{"OIDC_CLIENT_SECRET", "API_KEY", "NEW"}) {
		t.Errorf("keys: %v\n%s", got, out)
	}
	if !strings.Contains(out, "# from the vendor") || !strings.Contains(out, "  metrics:\n    ports: [metrics]") {
		t.Errorf("lost the owner's layout:\n%s", out)
	}
}

func TestAddSecretKeysCreatesList(t *testing.T) {
	out := AddSecretKeys("service:\n  name: x\n", []string{"K"})
	if out != "service:\n  name: x\n  secrets:\n    - K\n" {
		t.Errorf("got:\n%s", out)
	}
}

func TestRemoveSecretKey(t *testing.T) {
	out := RemoveSecretKey(svcYAML, "API_KEY")
	if got := DeclaredSecrets(out); !slices.Equal(got, []string{"OIDC_CLIENT_SECRET"}) {
		t.Errorf("keys: %v", got)
	}
	out = RemoveSecretKey(out, "OIDC_CLIENT_SECRET")
	if strings.Contains(out, "secrets:") || !strings.Contains(out, "  postgres: true\n  metrics:") {
		t.Errorf("emptied list should go:\n%s", out)
	}
}

// Deploy Jobs have no TTY: an env var supplies the value, nothing is read.
func TestSecretsFromEnvSkipPrompt(t *testing.T) {
	t.Setenv("YON_SECRET_API_KEY", "x")
	got, err := PromptSecrets([]string{"API_KEY"})
	if err != nil || got[0] != "x" {
		t.Fatalf("got %v, %v", got, err)
	}
}

func TestSetServiceKey(t *testing.T) {
	out := SetServiceKey(svcYAML, "postgres", "false")
	if ServiceKey(out, "postgres") != "false" || strings.Count(out, "postgres:") != 1 {
		t.Errorf("replace:\n%s", out)
	}
	out = SetServiceKey("service:\n  name: x\n", "postgres", "true")
	if out != "service:\n  name: x\n  postgres: true\n" {
		t.Errorf("append:\n%s", out)
	}
}
