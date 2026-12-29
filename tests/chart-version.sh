#!/usr/bin/env bash
set -euo pipefail
# A chart that changes must bump its Chart.yaml version: business repos pin
# YON's charts by tag (<chart>-v<version>, docs/business-template), and a tag
# must never mean two different charts. Compares the working tree to origin/main.
cd "$(dirname "$0")/.."

# CI's checkout is shallow and has no origin/main
git rev-parse -q --verify origin/main >/dev/null ||
  git fetch -q --depth=1 origin main:refs/remotes/origin/main
FAILED=0

for chart in charts/*/; do
  chart=${chart%/}
  if git diff --quiet origin/main -- "$chart"; then
    echo "ok   $chart unchanged"
    continue
  fi
  old=$(git show "origin/main:$chart/Chart.yaml" 2>/dev/null | yq -r .version || true)
  new=$(yq -r .version "$chart/Chart.yaml")
  if [ "$old" = "$new" ]; then
    echo "FAIL $chart changed but version is still $new: bump it (semver)"; FAILED=1
  else
    echo "ok   $chart $old -> $new"
  fi
done

exit $FAILED
