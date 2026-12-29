#!/usr/bin/env bash
set -euo pipefail
# Every namespace charts/yon-service creates is guarded (addons/project-guard.yaml,
# yon.dev/guarded): a pod needing host access its service.yaml doesn't grant is
# denied at its next restart, not at merge. This renders each such service and
# checks its pods against its own namespace grants with the policy's rules.
# Mirrors the CEL by hand; tests/e2e/projects/04-assert.yaml runs the real one.
# Needs helm and yq (the jq wrapper).
cd "$(dirname "$0")/.."

FAILED=0
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# The policy's checks, over the slurped render. hostNetwork turns container
# ports into hostPorts before admission, so they count as hostPorts here.
RULES='
  (.[] | select(.kind == "Namespace")) as $ns
  | ($ns.metadata.labels["yon.dev/privileged"] == "true") as $priv
  | (($ns.metadata.annotations["yon.dev/host-paths"] // "") | split(",") | map(select(startswith("/")))) as $paths
  | (($ns.metadata.annotations["yon.dev/host-ports"] // "") | split(",")) as $ports
  | [.[] | select(.kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet" or .kind == "CronJob")
     | (if .kind == "CronJob" then .spec.jobTemplate.spec.template.spec else .spec.template.spec end)]
  | map(. as $p | ($p.containers + ($p.initContainers // [])) as $cs
      | ($priv or ((($p.hostNetwork // false) or ($p.hostPID // false) or ($p.hostIPC // false)) | not))
      and ($priv or ($cs | all((.securityContext.privileged // false) == false and ((.securityContext.capabilities.add // []) | length) == 0)))
      and (($p.volumes // []) | all(.hostPath == null or (.hostPath.path as $h | ($h | contains("..") | not)
            and ($paths | any(. as $g | $h == $g or ($h | startswith(if ($g | endswith("/")) then $g else $g + "/" end)))))))
      and ($cs | all((.ports // []) | all(((.hostPort // (if $p.hostNetwork then .containerPort else 0 end)) as $hp
            | $hp == 0 or ($ports | index($hp | tostring) != null))))))
  | all'

check() { # label helm-args...
  local label=$1; shift
  if helm template x charts/yon-service "$@" | yq -s -e "$RULES" >/dev/null 2>&1; then
    echo "ok   $label: pods fit the namespace grants"
  else
    echo "FAIL $label: a pod needs host access its service.yaml doesn't grant"; FAILED=1
  fi
}

check hostports -f tests/fixtures/hostports/service.yaml -f tests/fixtures/hostports/local/values.yaml
check yon-ui -f addons/yon-system/yon-ui/service.yaml -f addons/yon-system/yon-ui/local/values.yaml

# The checker itself: the same service without its grant must fail
yq '.service.privileged = false' tests/fixtures/hostports/service.yaml > "$TMP/ungranted.json"
if helm template x charts/yon-service -f "$TMP/ungranted.json" -f tests/fixtures/hostports/local/values.yaml | yq -s -e "$RULES" >/dev/null 2>&1; then
  echo "FAIL checker passes a hostNetwork service without privileged (it checks nothing)"; FAILED=1
else
  echo "ok   checker rejects a hostNetwork service without its privileged grant"
fi

exit $FAILED
