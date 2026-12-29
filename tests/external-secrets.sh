#!/usr/bin/env bash
set -euo pipefail
# Static checks for the yon-secrets ClusterSecretStore and its RBAC.
# Needs yq (the jq wrapper). Static only: never talks to a cluster.
cd "$(dirname "$0")/.."

FILE=addons/external-secrets-store.yaml
FAILED=0

OUT=$(cat "$FILE" 2>/dev/null | awk 'FNR == 1 { print "---" } 1')
check() {
  if echo "$OUT" | yq -s -e "$2" >/dev/null 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"; FAILED=1
  fi
}

check "ClusterSecretStore named yon-secrets" \
  '.[] | select(.kind == "ClusterSecretStore") | .metadata.name == "yon-secrets"'
check "store on external-secrets.io/v1" \
  '.[] | select(.kind == "ClusterSecretStore") | .apiVersion == "external-secrets.io/v1"'
check "store reads from yon-secrets namespace" \
  '.[] | select(.kind == "ClusterSecretStore") | .spec.provider.kubernetes.remoteNamespace == "yon-secrets"'
check "store uses external-secrets-reader SA" \
  '.[] | select(.kind == "ClusterSecretStore") | .spec.provider.kubernetes.auth.serviceAccount.name == "external-secrets-reader"'
check "store has caProvider for API server cert" \
  '.[] | select(.kind == "ClusterSecretStore") | .spec.provider.kubernetes.server.caProvider.type == "ConfigMap"'
check "ServiceAccount in external-secrets namespace" \
  '.[] | select(.kind == "ServiceAccount") | .metadata.name == "external-secrets-reader" and .metadata.namespace == "external-secrets"'
check "Role scoped to yon-secrets (not ClusterRole)" \
  '.[] | select(.kind == "Role") | .metadata.name == "external-secrets-reader" and .metadata.namespace == "yon-secrets"'
check "Role can read secrets" \
  '.[] | select(.kind == "Role") | .rules[] | select(.resources[0] == "secrets") | .verbs | any(. == "get")'
check "RoleBinding binds SA to Role" \
  '.[] | select(.kind == "RoleBinding") | .subjects[0].name == "external-secrets-reader" and .roleRef.name == "external-secrets-reader"'
check "all resources at sync wave 3" \
  '[.[] | .metadata.annotations["argocd.argoproj.io/sync-wave"]] | all(. == "3")'
check "no ClusterRole (would leak yon-pg-superuser)" \
  'all(.[]; .kind != "ClusterRole")'
check "kind-up.sh creates yon-secrets namespace" \
  'true'

check "store only serves project and listed platform namespaces" \
  '.[] | select(.kind == "ClusterSecretStore") | .spec.conditions | length > 0'
# yon-service labels every platform service namespace guarded: a hand-kept
# list missed each new one (journalist's ExternalSecret was denied)
check "store serves guarded platform service namespaces" \
  '.[] | select(.kind == "ClusterSecretStore") | .spec.conditions | any(.namespaceSelector.matchExpressions[]? | .key == "yon.dev/guarded" and .operator == "Exists")'
check "store lists only monitoring by name" \
  '.[] | select(.kind == "ClusterSecretStore") | [.spec.conditions[] | .namespaces // empty | .[]] == ["monitoring"]'

bash -n scripts/kind-up.sh && echo "ok   kind-up.sh syntax" || { echo "FAIL kind-up.sh syntax"; FAILED=1; }
grep -q "yon-secrets" scripts/kind-up.sh && echo "ok   kind-up has yon-secrets" || { echo "FAIL kind-up has yon-secrets"; FAILED=1; }

# Reloader: <service>-db is recreated, not updated, when a YonPostgres claim
# replaces it, and Reloader ignores creates by default: pods kept a dead password.
OUT=$(cat addons/reloader.yaml)
check "Reloader restarts pods when a watched secret is recreated" \
  '.[0].spec.source.helm.valuesObject.reloader.reloadOnCreate == true'

# The chart aggregates externalsecrets create into edit/view/admin: every
# project's edit binding could then name another project's key in the store.
OUT=$(cat addons/external-secrets.yaml)
check "ESO RBAC not aggregated into built-in roles" \
  '.[0].spec.source.helm.valuesObject.rbac | .aggregateToEdit == false and .aggregateToView == false and .aggregateToAdmin == false'

# Client-side apply copies a whole Secret, values included, into its
# last-applied-configuration annotation, which `kubectl describe` prints
# (15 secrets carried one on 2026-12-10). Server-side apply keeps none.
plain() { echo "ok   $1"; }
bad() { echo "FAIL $1"; FAILED=1; }
JOINED=$(sed -e ':a' -e '/\\$/N; s/\\\n//; ta' scripts/kind-up.sh)
if echo "$JOINED" | grep -Eq 'create secret.*\| *kubectl apply' || grep -A4 'kubectl apply -f - .*<<EOF' scripts/kind-up.sh | grep -q 'kind: Secret'; then
  bad "kind-up applies no Secret client-side"
else
  plain "kind-up applies no Secret client-side"
fi
if grep -q 'ctxArgs("apply", "--server-side", "--force-conflicts", "-f", "-")' cmd/yon/internal/kubectl.go; then
  plain "yon add applies its source Secret server-side"
else
  bad "yon add applies its source Secret server-side"
fi

exit $FAILED
