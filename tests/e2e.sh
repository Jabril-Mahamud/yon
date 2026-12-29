#!/usr/bin/env bash
set -euo pipefail
# Live kuttl suite: needs `yon up`.
# Static checks live in the other tests/*.sh; this one talks to the cluster.
cd "$(dirname "$0")/.."

KUTTL=${KUTTL:-kubectl-kuttl}
command -v "$KUTTL" >/dev/null || { echo "kuttl not found: run mise install in the repo, or set KUTTL" >&2; exit 1; }
# Same target file as the CLI and kind-up.sh.
TARGET=$(cat "${YON_HOME:-$HOME/.config/yon}/target" 2>/dev/null || echo kind)
# The fixtures it asserts on (team-alpha/beta) exist on Kind only
[ "$TARGET" = kind ] || { echo "tests/e2e runs on the Kind sandbox only (target $TARGET)" >&2; exit 1; }
CONTEXT=kind-yon
kubectl config current-context | grep -qx "$CONTEXT" || { echo "current context is not $CONTEXT (target $TARGET)" >&2; exit 1; }

exec "$KUTTL" test --config tests/e2e/kuttl-test.yaml
