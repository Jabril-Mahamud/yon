#!/usr/bin/env bash
set -euo pipefail
# Static checks for addons/yon-system: buildkitd and the deploy Job's
# yon-deployer SA. The deployer's power is the git push token; in-cluster it
# only writes yon-secrets, so a broad Role here is a cluster-admin backdoor.
# Needs yq (the jq wrapper). Never talks to a cluster: tests/e2e/deploy-job
# runs the Job live.
cd "$(dirname "$0")/.."

FAILED=0
OUT=$(yq -s . addons/yon-system/*.yaml 2>/dev/null || echo '[]')
check() { # description jq-expr
  if echo "$OUT" | yq -e "$2" >/dev/null 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"; FAILED=1
  fi
}

RULES='[.[] | select(.kind == "Role" or .kind == "ClusterRole") | .rules[]]'
check "yon-system namespace" '[.[] | select(.kind == "Namespace" and .metadata.name == "yon-system")] | length == 1'
check "yon-deployer SA in yon-system" '[.[] | select(.kind == "ServiceAccount" and .metadata.name == "yon-deployer" and .metadata.namespace == "yon-system")] | length == 1'
check "no ClusterRole or ClusterRoleBinding" '[.[] | select(.kind == "ClusterRole" or .kind == "ClusterRoleBinding")] | length == 0'
check "Roles only in yon-secrets" '[.[] | select(.kind == "Role") | .metadata.namespace] | length > 0 and all(. == "yon-secrets")'
check "secrets: create, delete, get, patch only" "$RULES | map(select(.resources | index(\"secrets\"))) | length == 1 and (.[0].verbs | sort) == [\"create\",\"delete\",\"get\",\"patch\"]"
check "no pods/exec" "$RULES | all(.resources | index(\"pods/exec\") | not)"
check "no * verbs, resources or apiGroups" "$RULES | all((.verbs + .resources + .apiGroups) | index(\"*\") | not)"
check "binding: yon-deployer from yon-system" '[.[] | select(.kind == "RoleBinding") | .subjects[]] | . == [{"kind":"ServiceAccount","name":"yon-deployer","namespace":"yon-system"}]'

BK='.[] | select(.kind == "Deployment" and .metadata.name == "buildkitd")'
check "buildkitd in yon-system, 1 replica" "$BK | .metadata.namespace == \"yon-system\" and .spec.replicas == 1"
check "buildkitd image pinned (no latest)" "$BK | .spec.template.spec.containers[0].image | test(\"^moby/buildkit:v[0-9]\")"
check "buildkitd listens on tcp 1234" "$BK | .spec.template.spec.containers[0].args | index(\"--addr\") as \$i | .[\$i + 1] == \"tcp://0.0.0.0:1234\""
check "Service buildkitd:1234" '[.[] | select(.kind == "Service" and .metadata.name == "buildkitd") | .spec.ports[].port] == [1234]'
check "buildkitd.toml: both registry names plain http" '.[] | select(.kind == "ConfigMap") | .data["buildkitd.toml"] | test("yon-registry:5000") and test("localhost:5001") and test("http = true")'
check "every object sync-waved under metadata.annotations" 'all(.metadata.annotations["argocd.argoproj.io/sync-wave"] != null)'

# kind-up enables deploys on both targets (UI 6): the push token Secret and the
# deploys annotation. yon-ui's cookie secret is app-clients.sh's (tests/keycloak.sh).
UP=scripts/kind-up.sh
if grep -qE 'TARGET" = kind \] && \[ -f "\$YON_HOME/github-push-token" \]' "$UP"; then
  echo "FAIL kind-up writes yon-git-push on k3s too"; FAILED=1
else echo "ok   kind-up writes yon-git-push on k3s too"; fi
if grep -q 'yon.dev/deploys=enabled' "$UP"; then echo "ok   kind-up annotates yon-system deploys=enabled"
else echo "FAIL kind-up annotates yon-system deploys=enabled"; FAILED=1; fi

exit $FAILED
