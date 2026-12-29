#!/usr/bin/env bash
set -euo pipefail
# Static checks for ArgoCD and Grafana SSO through Keycloak, with roles from the
# groups claim. Needs yq (the jq wrapper). Static only: never talks to a cluster.
cd "$(dirname "$0")/.."

FAILED=0
check() { # description jq-expr yaml
  if echo "$3" | yq -e "$2" >/dev/null 2>&1; then echo "ok   $1"; else echo "FAIL $1"; FAILED=1; fi
}
grep_check() { # description pattern file
  if grep -qE -- "$2" "$3"; then echo "ok   $1"; else echo "FAIL $1"; FAILED=1; fi
}

ARGO=$(cat clusters/argocd-values.yaml 2>/dev/null || echo '{}')
check "ArgoCD knows its public URL (OIDC redirect)" '.configs.cm.url == "https://argocd.yon.localhost"' "$ARGO"
check "ArgoCD RBAC: yon-admins group is admin" '.configs.rbac["policy.csv"] | test("g, yon-admins, role:admin")' "$ARGO"
# Each platform's groups get its own AppProject's roles (charts/yon-project); with
# a default role every login would read every platform's apps
check "ArgoCD RBAC: no default role, so a login sees only its platform's apps" '.configs.rbac["policy.default"] == ""' "$ARGO"
check "ArgoCD RBAC reads the groups claim" '.configs.rbac.scopes == "[groups]"' "$ARGO"
check "ArgoCD serves plain http behind a TLS ingress" \
  '.configs.params["server.insecure"] == true and .server.ingress.enabled == true and .server.ingress.hostname == "argocd.yon.localhost" and .server.ingress.tls == true and .server.ingress.annotations["cert-manager.io/cluster-issuer"] == "yon-ca"' "$ARGO"
grep_check "kind-up renders ArgoCD's oidc.config with the YON CA as rootCA" 'rootCA: \|' scripts/kind-up.sh
grep_check "ArgoCD client secret comes from a part-of=argocd secret, not git" 'clientSecret: .*argocd-oidc:clientSecret' scripts/kind-up.sh
grep_check "kind-up labels argocd-oidc part-of argocd (ArgoCD only reads those)" 'label secret argocd-oidc .*app.kubernetes.io/part-of=argocd' scripts/kind-up.sh
grep_check "kind-up upgrades ArgoCD every run" '^helm upgrade --install argocd ' scripts/kind-up.sh
grep_check "with clusters/argocd-values.yaml" '-f clusters/argocd-values.yaml' scripts/kind-up.sh
# A failed run of a CronJob's Job made its app Degraded until the next success
# (~24h for daily jobs); Prometheus already alerts on the Job (KubeJobFailed).
check "ArgoCD counts CronJobs healthy whatever their last Job did" \
  '.configs.cm["resource.customizations.health.batch_CronJob"] | test("Healthy")' "$ARGO"
check "ArgoCD repo-server liveness tolerates a busy disk (10s timeout, >=5 min of failures)" \
  '.repoServer.livenessProbe | .timeoutSeconds >= 10 and .failureThreshold * 10 >= 300' "$ARGO"

KPS=$(yq '.spec.source.helm.valuesObject.grafana' addons/kube-prometheus-stack.yaml)
OAUTH=$(echo "$KPS" | yq '.["grafana.ini"]["auth.generic_oauth"]')
check "Grafana logs in through Keycloak's yon realm" \
  '.enabled == true and .client_id == "grafana" and (.auth_url | startswith("https://keycloak.yon.localhost/realms/yon/"))' "$OAUTH"
# The Main org shows every platform, so only yon-admins get a role there; a platform
# group's member gets None in Main and their org (tests/grafana-platforms.sh); anyone
# else no role, which strict refuses
check "Grafana: yon-admins Admin in Main, platform groups None, no group refused (strict)" \
  '.role_attribute_path == "'"contains(groups[*], 'yon-admins') && 'Admin' || length(groups[?ends_with(@, '-admin') || ends_with(@, '-member') || ends_with(@, '-viewer')]) > \`0\` && 'None' || ''"'" and .role_attribute_strict == true' "$OAUTH"
check "Grafana verifies Keycloak with the YON CA and reads the secret from a file" \
  '.tls_client_ca == "/etc/secrets/grafana-oidc/ca.crt" and .client_secret == "$__file{/etc/secrets/grafana-oidc/clientSecret}"' "$OAUTH"
check "Grafana mounts grafana-oidc (made by kind-up)" \
  '.extraSecretMounts | any(.secretName == "grafana-oidc" and .mountPath == "/etc/secrets/grafana-oidc")' "$KPS"
check "Grafana root_url + TLS ingress" \
  '.["grafana.ini"].server.root_url == "https://grafana.yon.localhost" and .ingress.enabled == true and .ingress.hosts == ["grafana.yon.localhost"] and .ingress.annotations["cert-manager.io/cluster-issuer"] == "yon-ca"' "$KPS"
grep_check "kind-up creates grafana-oidc in monitoring" '-n monitoring create secret generic grafana-oidc' scripts/kind-up.sh

exit $FAILED
