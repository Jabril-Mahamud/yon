#!/usr/bin/env bash
set -euo pipefail
# The server profile's registry clean-up (clusters/*/addons/registry-gc.yaml): its
# prune script against a fake registry tree (distribution's filesystem layout), its
# gate script against a fake kubectl, and the manifests' shape. Needs yq (the jq
# wrapper). Never talks to a cluster or a registry.
cd "$(dirname "$0")/.."

F=$(ls clusters/*/addons/registry-gc.yaml)
FAILED=0
ok() { # description command...
  if "${@:2}" >/dev/null 2>&1; then echo "ok   $1"; else echo "FAIL $1"; FAILED=1; fi
}
no() { ! "$@"; }
DOCS=$(yq -s . "$F")
REG=$(yq -s . "$(dirname "$F")/registry.yaml")
check() { ok "$1" jq -e "$2" <<<"${3:-$DOCS}"; } # description jq-expr [json]
P='.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec'

check "gate, prune, then lift, one at a time" \
  "([$P | .initContainers[].name] == [\"gate\", \"prune\"]) and ([$P | .containers[].name] == [\"lift\"]) and (.[] | select(.kind == \"CronJob\") | .spec.concurrencyPolicy == \"Forbid\")"
check "a clean-up that dies takes its quota with it: the Job ends and expires" \
  '.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec | .backoffLimit == 0 and .activeDeadlineSeconds <= 7200 and .ttlSecondsAfterFinished <= 3600'
check "a failed prune still reaches lift" "$P | .initContainers[1].command[2] == \"sh /scripts/prune.sh || touch /work/failed\""
check "only the prune touches the store, as root without capabilities; the rest is non-root" \
  "$P | ([.initContainers[], .containers[]] | all(.securityContext | .capabilities.drop == [\"ALL\"] and .allowPrivilegeEscalation == false)) and ([.initContainers[], .containers[] | select(any(.volumeMounts[]; .name == \"data\")) | .name] == [\"prune\"]) and ([.initContainers[], .containers[] | select(.securityContext.runAsNonRoot | not) | .name] == [\"prune\"])"
check "every image pinned by digest, every container memory-capped" \
  "[$P | (.initContainers[], .containers[]) | .resources.limits.memory != null and (.image | test(\"@sha256:\"))] | length == 3 and all"
check "the prune runs the registry's own image" \
  "($P | .initContainers[1].image) == ($(jq -c '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].image' <<<"$REG"))"
check "cluster-wide it only lists workloads: no Secrets, no writes" \
  '[.[] | select(.kind == "ClusterRole") | .rules[]] | all(.verbs == ["list"]) and ([.[].resources[]] | index("secrets") == null and index("*") == null)'
check "in namespaces: ArgoCD's apps read-only, and its own quota" \
  '[.[] | select(.kind == "Role") | [.metadata.namespace, .rules]] == [["argocd", [{"apiGroups":["argoproj.io"],"resources":["applications"],"verbs":["list"]}]], ["yon-system", [{"apiGroups":[""],"resources":["resourcequotas"],"verbs":["create"]},{"apiGroups":[""],"resources":["resourcequotas"],"resourceNames":["registry-gc"],"verbs":["get","delete"]}]]]'
check "its pod is neither buildkitd nor the registry to a network policy" \
  '.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.template.metadata.labels == {"app": "registry-gc"}'
# A swept blob a cache still lists would make the next push skip uploading it
check "the registry has no blob cache, so it needs no restart after a sweep" \
  '.[] | select(.kind == "ConfigMap") | .data | length == 2 and all(.[]; test("cache") | not)' "$REG"
# The gate rests on this: another way to push would run through a sweep
check "only buildkitd reaches the push port" \
  '.[] | select(.kind == "NetworkPolicy" and .metadata.name == "registry") | [.spec.ingress[] | select(any(.ports[]; .port == 5001)) | .from] == [[{"podSelector":{"matchLabels":{"app":"buildkitd"}}}]]' "$REG"

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/bin" "$T/work"
for s in gate prune; do jq -r ".[] | select(.kind == \"ConfigMap\") | .data[\"$s.sh\"]" <<<"$DOCS" > "$T/$s.sh"; done

### prune.sh against a fake tree: indexes with children
V2=$T/docker/registry/v2
hex() { printf '%064d' "$1"; }
blob() { # digest-number content
  local h; h=$(hex "$1"); mkdir -p "$V2/blobs/sha256/${h:0:2}/$h"; printf '%s' "$2" > "$V2/blobs/sha256/${h:0:2}/$h/data"
}
manifest() { # repo digest-number: a revision link
  local h; h=$(hex "$2"); mkdir -p "$V2/repositories/$1/_manifests/revisions/sha256/$h"; echo "sha256:$h" > "$V2/repositories/$1/_manifests/revisions/sha256/$h/link"
}
tag() { # repo tag index-number child-number age-minutes: an index with one child, tagged
  local i c; i=$(hex "$3"); c=$(hex "$4")
  blob "$3" "{\"manifests\":[{\"digest\":\"sha256:$c\"}]}"; blob "$4" '{"layers":[]}'
  manifest "$1" "$3"; manifest "$1" "$4"
  mkdir -p "$V2/repositories/$1/_manifests/tags/$2/current"
  echo "sha256:$i" > "$V2/repositories/$1/_manifests/tags/$2/current/link"
  touch -d "-$5 minutes" "$V2/repositories/$1/_manifests/tags/$2/current/link"
}
# app: five tags, the oldest (a1) in use; KEEP=2 keeps a5 a4 (newest) and a1 (in use)
for n in 1 2 3 4 5; do tag app "a$n" "1$n" "2$n" "$((60 - n))"; done
tag pinned p1 31 41 90 # deployed by digest only
tag solo s1 51 61 90   # under KEEP
# both: the oldest deployed as tag@digest
for n in 1 2 3 4; do tag both "b$n" "7$n" "8$n" "$((60 - n))"; done
# yon-ui and an app ArgoCD hasn't synced: nothing goes. app-x isn't app's component
for n in 1 2 3 4; do tag yon-ui "v$n" "10$n" "11$n" "$((60 - n))"; tag shop-web-api "w$n" "12$n" "13$n" "$((60 - n))"; tag shop-website "x$n" "14$n" "15$n" "$((60 - n))"; done
in_use() { printf '%s\n' "localhost:5001/app:a1" "localhost:5001/pinned@sha256:$(hex 31)" "localhost:5001/both:b1@sha256:$(hex 71)" > "$T/work/in-use"; }
in_use; echo shop-web > "$T/work/unsynced"

run() { ROOT=$T WORK=$T/work KEEP=2 GC="touch $T/swept" sh "$T/prune.sh" >"$T/out" 2>&1; }
tags() { ls "$V2/repositories/$1/_manifests/tags" | sort | tr '\n' ' '; }
revs() { ls "$V2/repositories/$1/_manifests/revisions/sha256" | wc -l; }
is() { [ "$(tags "$1")" = "$2" ] && [ "$(revs "$1")" = "$3" ]; } # repo tags revisions

: > "$T/work/in-use"
ok "an empty in-use list (kubectl failed?) refuses to prune" no run
in_use; rm "$T/work/unsynced"
ok "a missing list of unsynced apps refuses to prune" no run
ok "... and neither deleted or swept anything" eval 'is app "a1 a2 a3 a4 a5 " 10 && [ ! -e "$T/swept" ]'
echo shop-web > "$T/work/unsynced"
ok "prunes, then sweeps" eval 'run && [ -e "$T/swept" ]'
ok "keeps the newest KEEP tags, the ones in use and their indexes' children, drops the rest" is app "a1 a4 a5 " 6
ok "a digest in use is untouched" is pinned "p1 " 2
ok "a repo under KEEP is untouched" is solo "s1 " 2
ok "a tag@digest in use keeps its tag and manifests" is both "b1 b3 b4 " 6
ok "yon-ui keeps every tag" is yon-ui "v1 v2 v3 v4 " 8
ok "an app ArgoCD hasn't synced keeps every tag, its components too" is shop-web-api "w1 w2 w3 w4 " 8
ok "... but not an app whose name only starts the same" is shop-website "x3 x4 " 4

### gate.sh against a fake kubectl: files say what each `get` answers
cat > "$T/bin/kubectl" <<'SH'
#!/bin/sh
echo "$*" >> "$K/log"
case "$*" in
  *"get jobs "*) [ ! -e "$K/jobs-fail" ] || exit 1; cat "$K/jobs"; [ ! -e "$K/late" ] || mv "$K/late" "$K/jobs" ;;
  *"get pods -l"*) cat "$K/pods" ;;
  *"create -f -"*) cat > "$K/quota" ;;
  *"delete resourcequota"*) rm -f "$K/quota" ;;
  *"get resourcequota"*) echo '{"count/jobs.batch":"0"}' ;;
  *"get pods,"*) printf 'localhost:5001/app:a1 docker.io/x:1 localhost:5001/old:r1'; [ ! -e "$K/images-fail" ] || exit 1 ;;
  *"get applications"*) printf 'app Synced\nshop-web OutOfSync\nnew-app \nodd Unknown\n' ;;
  *) exit 1 ;;
esac
SH
printf '#!/bin/sh\n' > "$T/bin/sleep"; chmod +x "$T"/bin/*
export K=$T/k; mkdir "$K"
gate() { rm -f "$K/quota" "$K/log" "$T"/work/*; JOB_NAME=registry-gc-1 JOB_UID=u-1 WORK=$T/work PATH=$T/bin:$PATH timeout 30 sh "$T/gate.sh" >"$T/out" 2>&1; }
printf 'deploy-1 SuccessCriteriaMet Complete\ndeploy-2 FailureTarget Failed\nregistry-gc-1 \n' > "$K/jobs"; echo registry-gc-1-abc > "$K/pods"

ok "nothing building: deploys are held back" eval 'gate && [ -e "$K/quota" ]'
check "... by a quota of no new Jobs that dies with the clean-up's own Job" \
  '.kind == "ResourceQuota" and .metadata.namespace == "yon-system" and .spec.hard == {"count/jobs.batch": "0"} and .metadata.ownerReferences == [{"apiVersion": "batch/v1", "kind": "Job", "name": "registry-gc-1", "uid": "u-1"}]' "$(yq . "$K/quota")"
ok "... before it lists what's in use" eval '[ "$(grep -n "create -f" "$K/log" | cut -d: -f1)" -lt "$(grep -n "get pods," "$K/log" | cut -d: -f1)" ]'
ok "... rollback ReplicaSets and CronJobs included" grep -q 'get pods,.*replicasets.*cronjobs' "$K/log"
ok "in use: this registry's images only" [ "$(cat "$T/work/in-use")" = $'localhost:5001/app:a1\nlocalhost:5001/old:r1' ]
ok "every app not Synced is listed, never-synced ones too" [ "$(tr '\n' ' ' < "$T/work/unsynced")" = "shop-web new-app odd " ]
touch "$K/images-fail"
ok "a failed image list fails the gate and lifts the quota" eval '! gate && [ ! -e "$K/quota" ]'
rm "$K/images-fail"; touch "$K/jobs-fail"
ok "a failed Job list isn't read as nothing building" eval '! gate && [ ! -e "$K/quota" ]'
rm "$K/jobs-fail"; cp "$K/jobs" "$T/idle"
echo 'deploy-3 ' >> "$K/jobs"
ok "a build that never ends: gives up, deploys never held back" eval '! gate && ! grep -q "create -f" "$K/log"'
cp "$T/idle" "$K/jobs"; echo deploy-4-abc >> "$K/pods"
ok "a deleted Job's pod still running counts as a build" no gate
echo registry-gc-1-abc > "$K/pods"; cp "$K/jobs" "$K/late"; echo 'deploy-5 ' >> "$K/late"
ok "a build that slipped in before the quota: lifts it and waits" eval '! gate && grep -q "create -f" "$K/log" && [ ! -e "$K/quota" ]'

exit $FAILED
