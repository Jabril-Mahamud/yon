#!/usr/bin/env bash
set -euo pipefail
# Static checks for addons/project-guard.yaml, the admission policy that keeps
# project pods off the host unless their namespace grants it. Needs yq (the jq
# wrapper). Never talks to a cluster: the CEL itself is exercised live by
# tests/e2e/projects/04-assert.yaml.
cd "$(dirname "$0")/.."

FAILED=0
OUT=$(yq -s . addons/project-guard.yaml 2>/dev/null || echo '[]')
check() { # description jq-expr
  if echo "$OUT" | yq -e "$1" >/dev/null 2>&1; then
    echo "ok   $2"
  else
    echo "FAIL $2"; FAILED=1
  fi
}
rule() { # description substring that must appear in some validation
  check "[.[] | select(.kind == \"ValidatingAdmissionPolicy\") | (.spec.variables + .spec.validations)[].expression] | any(contains($(jq -Rn --arg s "$1" '$s')))" "$2"
}

VAP='.[] | select(.kind == "ValidatingAdmissionPolicy")'
BIND='.[] | select(.kind == "ValidatingAdmissionPolicyBinding")'
check "[.[] | .apiVersion == \"admissionregistration.k8s.io/v1\"] | length == 3 and all" \
  "one policy + two bindings, admissionregistration.k8s.io/v1"
check "($VAP | .metadata.name) as \$n | [$BIND | .spec.policyName == \$n] | length == 2 and all" "both bindings point at the policy"
check "$VAP | .spec.failurePolicy == \"Fail\"" "failurePolicy Fail (a broken policy blocks, not waves through)"
check "[$BIND | .spec.validationActions == [\"Deny\"]] | all" "bindings deny (not just warn or audit)"
check "$VAP | .metadata.annotations[\"argocd.argoproj.io/sync-wave\"] | tonumber < 7" \
  "syncs before projects (wave 7)"
check "[$BIND | .spec.matchResources.namespaceSelector.matchExpressions] | sort == [[{\"key\":\"yon.dev/guarded\",\"operator\":\"Exists\"}], [{\"key\":\"yon.dev/project\",\"operator\":\"Exists\"}]]" \
  "bound to project namespaces and guarded platform-service namespaces, addons untouched"
check "$VAP | .spec.matchConstraints.namespaceSelector == null" \
  "the policy itself has no namespaceSelector (it would AND away one of the bindings)"
check "$VAP | .spec.matchConstraints.resourceRules | any(.apiGroups == [\"\"] and (.resources | index(\"pods\")) and (.operations | sort) == [\"CREATE\",\"UPDATE\"])" \
  "matches pods on CREATE and UPDATE"

# The grants it reads off the namespace (charts/yon-project namespace.yaml)
rule "yon.dev/privileged" "reads the privileged label"
rule "yon.dev/host-paths" "reads the host-paths annotation"
rule "yon.dev/host-ports" "reads the host-ports annotation"
rule "yon.dev/privileged-for" "reads the privileged-for annotation (privileged as a list)"
rule "variables.podLabels['yon.dev/group'] == n" "privileged-for matches the pod's group"
rule "variables.podLabels['app.kubernetes.io/name'] == n" "privileged-for matches the pod's service name"
# What it covers
rule "initContainers" "init containers checked too"
rule "ephemeralContainers" "ephemeral containers checked too"
# (a) privilege
for f in hostNetwork hostPID hostIPC privileged capabilities.add Bidirectional; do
  rule "$f" "denies $f without the privileged label"
done
# (b) hostPath: prefix on a path boundary, no traversal
rule "hostPath" "checks hostPath volumes"
rule "'..'" "denies hostPath containing .."
rule "+ '/'" "hostPath prefix matches on a path boundary (/tmp doesn't grant /tmpfoo)"
# (c) hostPort
rule "hostPort" "checks hostPorts against the list"

exit $FAILED
