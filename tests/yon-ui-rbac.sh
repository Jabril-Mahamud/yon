#!/usr/bin/env bash
set -euo pipefail
# Static checks for the yon-ui service account.
# The UI reads the cluster and starts deploy Jobs; a broad rule here makes
# every yon-admins login a cluster-admin backdoor. Needs yq (the jq wrapper).
cd "$(dirname "$0")/.."

FAILED=0
OUT=$(yq -s . addons/yon-system/yon-ui/rbac/*.yaml 2>/dev/null || echo '[]')
check() { # description jq-expr
  if echo "$OUT" | yq -e "$2" >/dev/null 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"; FAILED=1
  fi
}

RULES='[.[] | select(.kind == "Role" or .kind == "ClusterRole") | .rules[]]'
CR='[.[] | select(.kind == "ClusterRole") | .rules[]]'
check "yon-ui SA in yon-ui" '[.[] | select(.kind == "ServiceAccount" and .metadata.name == "yon-ui" and .metadata.namespace == "yon-ui")] | length == 1'
check "ClusterRole: get/list only" "$CR | length > 0 and all(.verbs | all(. == \"get\" or . == \"list\"))"
check "ClusterRole: no secrets" "$CR | all(.resources | index(\"secrets\") | not)"
check "Roles only in yon-system" '[.[] | select(.kind == "Role") | .metadata.namespace] | length > 0 and all(. == "yon-system")'
check "secrets: create only, yon-system Role only" "[.[] | select(.kind == \"Role\" or .kind == \"ClusterRole\") | select(.rules | any(.resources | index(\"secrets\")))] | length == 1 and .[0].kind == \"Role\" and ([.[0].rules[] | select(.resources | index(\"secrets\")) | .verbs] == [[\"create\"]])"
check "jobs: create/delete in yon-system" '[.[] | select(.kind == "Role") | .rules[] | select(.resources | index("jobs")) | .verbs | sort] == [["create","delete"]]'
check "deployments and cronjobs readable cluster-wide (service groups), list only for deployments" "$CR | [.[] | select(.resources | index(\"deployments\")) | .verbs] == [[\"list\"]] and ([.[] | select(.resources | index(\"cronjobs\")) | .verbs] == [[\"get\",\"list\"]])"
# The API reads only yon-system deploy Job logs; cluster-wide pods/log would show
# every app's log output to anyone with the SA's token. pods get/list stays
# cluster-wide: the status lists each service's pods (ReadStatus).
check "pods/log: get, yon-system Role only" "[.[] | select(.kind == \"Role\" or .kind == \"ClusterRole\") | select(.rules | any(.resources | index(\"pods/log\")))] | length == 1 and .[0].kind == \"Role\" and ([.[0].rules[] | select(.resources | index(\"pods/log\")) | .verbs] == [[\"get\"]])"
check "no pods/exec" "$RULES | all(.resources | index(\"pods/exec\") | not)"
check "no * verbs, resources or apiGroups" "$RULES | all((.verbs + .resources + .apiGroups) | index(\"*\") | not)"
check "bindings: only yon-ui/yon-ui" '[.[] | select(.kind == "RoleBinding" or .kind == "ClusterRoleBinding") | .subjects[]] | length > 0 and all(. == {"kind":"ServiceAccount","name":"yon-ui","namespace":"yon-ui"})'

# The API trusts the proxy's identity headers; the proxy must not trust a client's.
if grep -q -- '--reverse-proxy' addons/yon-system/yon-ui/service.yaml; then
  echo "FAIL oauth2-proxy without --reverse-proxy"; FAILED=1
else
  echo "ok   oauth2-proxy without --reverse-proxy"
fi

# Problem: a fresh yon-ui sync hung: the pod mounts yon-ui-tls (for the CA), which
# cert-manager only writes once the Ingress exists, and ArgoCD applies the Ingress
# after the Deployment is healthy.
# Fix: the ca volume is optional; oauth2-proxy restarts until the secret lands.
# Context: hit on the notch-ui -> yon-ui rename (2026-11-15).
UI=$(helm template yon-ui charts/yon-service -f addons/yon-system/yon-ui/service.yaml -f addons/yon-system/yon-ui/local/values.yaml 2>/dev/null | yq -s . || echo '[]')
if echo "$UI" | yq -e '.[] | select(.kind == "Deployment") | .spec.template.spec.volumes[] | select(.name == "ca") | .secret.optional == true' >/dev/null 2>&1; then
  echo "ok   ca volume optional (first sync doesn't wait on its own Ingress cert)"
else
  echo "FAIL ca volume optional (first sync doesn't wait on its own Ingress cert)"; FAILED=1
fi

exit $FAILED
