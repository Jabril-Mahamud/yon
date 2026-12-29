#!/usr/bin/env bash
set -euo pipefail
# Static checks for addons/secret-key-guard.yaml: an ExternalSecret in a project
# (or platform-service) namespace reads only keys named after that namespace.
# The CEL itself needs a live cluster (server dry runs).
cd "$(dirname "$0")/.."

FAILED=0
OUT=$(yq -s . addons/secret-key-guard.yaml 2>/dev/null || echo '[]')
check() { # jq-expr description
  if echo "$OUT" | yq -e "$1" >/dev/null 2>&1; then echo "ok   $2"; else echo "FAIL $2"; FAILED=1; fi
}
VAP='.[] | select(.kind == "ValidatingAdmissionPolicy")'
BIND='.[] | select(.kind == "ValidatingAdmissionPolicyBinding")'
check "[.[] | .apiVersion == \"admissionregistration.k8s.io/v1\"] | length == 3 and all" "one policy + two bindings, v1"
check "($VAP | .metadata.name) as \$n | [$BIND | .spec.policyName == \$n] | length == 2 and all" "both bindings point at the policy"
check "$VAP | .spec.failurePolicy == \"Fail\"" "failurePolicy Fail (a broken policy blocks, not waves through)"
check "[$BIND | .spec.validationActions == [\"Deny\"]] | all" "bindings deny"
check "[.[] | .metadata.annotations[\"argocd.argoproj.io/sync-wave\"] | tonumber < 7] | all" "syncs before projects (wave 7)"
check "[$BIND | .spec.matchResources.namespaceSelector.matchExpressions] | sort == [[{\"key\":\"yon.dev/guarded\",\"operator\":\"Exists\"}], [{\"key\":\"yon.dev/project\",\"operator\":\"Exists\"}]]" \
  "bound to project and platform-service namespaces, addons (monitoring) untouched"
check "$VAP | .spec.matchConstraints.resourceRules | any(.apiGroups == [\"external-secrets.io\"] and .resources == [\"externalsecrets\"] and (.operations | sort) == [\"CREATE\",\"UPDATE\"])" \
  "matches ExternalSecrets on CREATE and UPDATE"
check "$VAP | .spec.variables[] | select(.name == \"prefix\") | .expression == \"namespaceObject.metadata.name + '-'\"" "prefix is the namespace plus a dash"
check "$VAP | [.spec.validations[].expression] | any(contains(\"dataFrom\")) and any(contains(\"remoteRef.key.startsWith(variables.prefix)\"))" \
  "denies dataFrom, and any key outside the prefix"

# Every key the chart renders for a live project service passes the prefix rule
for f in platforms/*/projects/*/services/*/service.yaml; do
  case $f in platforms/sandbox/*) continue;; esac
  [ "$(yq '.service.secrets // [] | length' "$f")" = 0 ] && continue
  ns=$(echo "$f" | cut -d/ -f4)
  keys=$(helm template x charts/yon-service --set "namespace=$ns" -f "$f" -f "$(dirname "$f")/local/values.yaml" 2>/dev/null \
    | yq -r 'select(.kind == "ExternalSecret") | .spec.data[].remoteRef.key' | sort -u)
  bad=$(echo "$keys" | grep -v "^$ns-" || true)
  if [ -n "$keys" ] && [ -z "$bad" ]; then echo "ok   $f keys start with $ns-"; else echo "FAIL $f keys start with $ns- (got: $keys)"; FAILED=1; fi
done
exit $FAILED
