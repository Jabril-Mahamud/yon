#!/usr/bin/env bash
set -euo pipefail
# addons/pod-gc.yaml: which dead pods its script deletes, run against a fake
# kubectl, and the manifests' shape. Needs yq (the jq wrapper). Never talks to a cluster.
cd "$(dirname "$0")/.."

DOCS=$(yq -s . addons/pod-gc.yaml)
FAILED=0
check() { if jq -e "$2" <<<"$DOCS" >/dev/null; then echo "ok   $1"; else echo "FAIL $1"; FAILED=1; fi; }
same() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want [$2], got [$3]"; FAILED=1; fi; }
C='.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[0]'

check "it may list and delete pods, nothing else" \
  '[.[] | select(.kind | test("Role$")) | .rules] == [[{"apiGroups": [""], "resources": ["pods"], "verbs": ["list", "delete"]}]]'
check "non-root, no capabilities, image pinned, memory capped" \
  "$C | .securityContext.runAsNonRoot and .securityContext.capabilities.drop == [\"ALL\"] and (.image | test(\"@sha256:\")) and .resources.limits.memory != null"
for root in clusters/kind.yaml clusters/server.yaml; do
  same "$root syncs it" 0 "$(yq -r 'select(.metadata.name == "root") | .spec.source.directory.exclude' "$root" | grep -c pod-gc || true)"
done

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
jq -r "$C | .command[2]" <<<"$DOCS" > "$T/gc.sh"
cat > "$T/bin/kubectl" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" get "*) echo "$*" >> "$T/gets"; [ ! -e "$T/broken" ] || exit 1; cat "$T/pods" ;;
  *" delete "*) echo "$2/$5" >> "$T/deleted" ;;
esac
SH
chmod +x "$T/bin/kubectl"
ago() { date -u -d "$1 ago" +%FT%TZ; }
run() { : > "$T/deleted"; T=$T PATH=$T/bin:$PATH sh -ec "$(cat "$T/gc.sh")" >/dev/null 2>&1; }
# namespace name owner created died
cat > "$T/pods" <<PODS
shop   evicted      ReplicaSet $(ago '3 days')     $(ago '2 hours')
shop   just-died    ReplicaSet $(ago '3 days')     $(ago '10 minutes')
shop   no-condition ReplicaSet $(ago '2 hours')    <none>
shop   new-nocond   ReplicaSet $(ago '10 minutes') <none>
shop   backup-1     Job        $(ago '3 days')     $(ago '2 days')
db     pg-1         Cluster    $(ago '3 days')     $(ago '2 days')
shop   by-hand      <none>     $(ago '3 days')     $(ago '2 days')
PODS
run
same "only app pods dead for over an hour go" "shop/evicted shop/no-condition" "$(xargs < "$T/deleted")"
same "it asks for failed pods only" 1 "$(grep -c -- '--field-selector=status.phase=Failed' "$T/gets")"
: > "$T/pods"; run
same "nothing dead, nothing deleted" "" "$(cat "$T/deleted")"
touch "$T/broken"
same "a failed list fails the Job" failed "$(run && echo passed || echo failed)"

exit "$FAILED"
