#!/usr/bin/env bash
set -euo pipefail
# docs/business-template: its example platform renders with this tree's charts.
# How a server reads it (ApplicationSets, AppProjects, hardening) is
# tests/server-profile.sh's. Needs helm and yq.
cd "$(dirname "$0")/.."

SHOP=docs/business-template/platforms/acme/projects/shop
FAILED=0
check() { # description jq-expression input
  if echo "$3" | yq -s -e "$2" >/dev/null 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"; FAILED=1
  fi
}

check "example project renders its namespace" 'any(.[]; .kind == "Namespace" and .metadata.name == "shop")' \
  "$(helm template shop charts/yon-project -f $SHOP/project.yaml --set platform=acme)"
check "example service renders a Deployment in the shop namespace" \
  'any(.[]; .kind == "Deployment" and .metadata.namespace == "shop")' \
  "$(helm template shop-web charts/yon-service -f $SHOP/services/web/service.yaml -f $SHOP/services/web/local/values.yaml --set namespace=shop --set podSecurity=restricted)"

exit $FAILED
