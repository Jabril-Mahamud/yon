#!/usr/bin/env bash
set -euo pipefail
# kubeconform -strict over every service and project, rendered the way the
# ApplicationSets render them: a field the apiserver would reject or drop
# fails here, not on a live sync. CRDs (ExternalSecret, YonPostgres) have no
# schema and are skipped. Needs kubeconform (mise install) and network for schemas.
cd "$(dirname "$0")/.."

if ! command -v kubeconform >/dev/null; then
  echo "skip manifests (needs kubeconform: mise install)"
  exit 0
fi
FAILED=0
K8S=1.36.0 # the k3s minor; schemas per patch release lag

conform() { # label: stdin manifests
  if out=$(kubeconform -strict -ignore-missing-schemas -kubernetes-version "$K8S" -summary - 2>&1); then
    echo "ok   $1"
  else
    echo "FAIL $1"; echo "$out" | grep -v '^Summary' | sed 's/^/     /'; FAILED=1
  fi
}

for f in addons/yon-system/yon-ui/service.yaml platforms/*/projects/*/services/*/service.yaml; do
  dir=$(dirname "$f")
  args=(-f "$f" -f "$dir/local/values.yaml")
  # Same as RenderArgs: project services render into their project namespace
  project=$(sed -n 's|^platforms/[^/]*/projects/\([^/]*\)/services/.*|\1|p' <<<"$dir")
  if [ -n "$project" ]; then args+=(--set "namespace=$project"); fi
  helm template x charts/yon-service "${args[@]}" | conform "$dir"
done
for f in platforms/*/projects/*/project.yaml; do
  helm template x charts/yon-project -f "$f" | conform "$f"
done

exit $FAILED
