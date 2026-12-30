#!/usr/bin/env bash
set -euo pipefail
# Static checks for the server target's off-box backups (clusters/server/addons/
# backups*.yaml): yon-pg to S3 through the barman-cloud plugin, yon-secrets
# encrypted to the same bucket. Needs yq (the jq wrapper). Never talks to a cluster.
cd "$(dirname "$0")/.."

FAILED=0
check() { # description jq-expr yaml
  if echo "$3" | yq -e "$2" >/dev/null 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"; FAILED=1
  fi
}

PG=$(yq -s . clusters/server/addons/backups-postgres.yaml 2>/dev/null || echo '[]')
SEC=$(yq -s . clusters/server/addons/backups-secrets.yaml 2>/dev/null || echo '[]')
# The hook's heredoc is what lands on the cluster: pull it out and parse it.
HOOK=$(echo "$PG" | yq -r '.[] | select(.kind == "Job") | .spec.template.spec.containers[0].command[2]' 2>/dev/null || true)
APPLIED=$(sed -n '/<<EOF/,/^EOF/p' <<<"$HOOK" | sed '1d;$d' | yq -s . 2>/dev/null || echo '[]')
STORE=$(echo "$APPLIED" | yq '.[] | select(.kind == "ObjectStore")' 2>/dev/null || echo null)
CLUSTER=$(echo "$APPLIED" | yq '.[] | select(.kind == "Cluster")' 2>/dev/null || echo null)

check "plugin-barman-cloud installs next to the operator (cnpg-system)" \
  '.[] | select(.kind == "Application" and .spec.source.chart == "plugin-barman-cloud") | .spec.destination.namespace == "cnpg-system"' "$PG"
check "hook applies under its own field manager after the root's yon-pg exists" \
  'test("wait --for=create cluster/yon-pg") and test("--server-side --force-conflicts --field-manager=yon-backups")' "$(jq -Rs . <<<"$HOOK")"
check "WAL archiving on: yon-pg's plugin is the WAL archiver for the ObjectStore" \
  '.metadata.name == "yon-pg" and (.spec.plugins[] | .name == "barman-cloud.cloudnative-pg.io" and .isWALArchiver == true and .parameters.barmanObjectName == "yon-pg-backups")' "$CLUSTER"
check "a retention policy is set" '.spec.retentionPolicy | test("^[1-9][0-9]*[dwm]$")' "$STORE"
check "bucket and endpoint come from the Secret, not git" \
  '.spec.configuration.destinationPath == "s3://${BUCKET}/" and .spec.configuration.endpointURL == "${ENDPOINT}"' "$STORE"
check "S3 keys come from the yon-backup-s3 Secret" \
  '.spec.configuration.s3Credentials | .accessKeyId.name == "yon-backup-s3" and .secretAccessKey.name == "yon-backup-s3"' "$STORE"
check "nightly base backup through the plugin" \
  '.[] | select(.kind == "ScheduledBackup") | .spec.cluster.name == "yon-pg" and .spec.method == "plugin" and .spec.pluginConfiguration.name == "barman-cloud.cloudnative-pg.io"' "$PG"

check "no yon-backup-s3: the hook exits 0 (backups off, sync passes) before touching yon-pg" \
  'index("[ -n \"${BUCKET:-}\" ] || {") < index("kubectl -n platform-db wait") and test("backups off\"; exit 0")' "$(jq -Rs . <<<"$HOOK")"
check "the hook's bucket and endpoint refs are optional" \
  '[.[] | select(.kind == "Job") | .spec.template.spec.containers[0].env[] | select(.name == "BUCKET" or .name == "ENDPOINT") | .valueFrom.secretKeyRef.optional] == [true, true]' "$PG"

UPLOAD=$(echo "$SEC" | yq '.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[0]' 2>/dev/null || echo null)
check "secrets dump is gpg-encrypted, the plaintext removed, before the upload" \
  '.command[2] | test("gpg --batch .*--recipient-file") and index("--encrypt /dump/yon-secrets.yaml") < index("rm /dump/yon-secrets.yaml") and index("rm /dump/yon-secrets.yaml") < index("upload_file") and test("upload_file.*\n.*yon-secrets\\.yaml\\.gpg ")' "$UPLOAD"
check "secrets upload reads endpoint, keys and the public key from the Secret" \
  '[.env[] | select(.valueFrom.secretKeyRef.name == "yon-backup-s3") | .name] | contains(["BUCKET", "AWS_ENDPOINT_URL", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "GPG_PUBLIC_KEY"])' "$UPLOAD"
check "plaintext dump lives in memory only" \
  '.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.volumes[] | select(.name == "dump") | .emptyDir.medium == "Memory"' "$SEC"
check "secrets reader is list-only, scoped to yon-secrets" \
  '.[] | select(.kind == "Role") | .metadata.namespace == "yon-secrets" and .rules == [{"apiGroups": [""], "resources": ["secrets"], "verbs": ["list"]}]' "$SEC"

IMG=$(yq -s . clusters/server/addons/backups-images.yaml 2>/dev/null || echo '[]')
check "images: the job has no Kubernetes token, and no Secret still lets it pass" \
  '.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec | .automountServiceAccountToken == false and ([.containers[0].env[] | .valueFrom.secretKeyRef // empty | .optional] | all and length == 4)' "$IMG"
# sync.py itself, against a folder standing in for the bucket
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
echo "$IMG" | yq -r '.[] | select(.kind == "ConfigMap") | .data["sync.py"]' > "$T/sync.py"
if python3 - "$T" <<'PY'
import contextlib, io, sys
from pathlib import Path
T = Path(sys.argv[1]); sys.path.insert(0, str(T)); sys.dont_write_bytecode = True
import sync

class S3:
    def __init__(self): self.o, self.log = {}, []
    def get_paginator(self, _): return self
    def paginate(self, Bucket, Prefix): return [{}, {"Contents": [{"Key": k} for k in self.o if k.startswith(Prefix)]}]
    def upload_file(self, f, _, k): self.o[k] = Path(f).read_bytes(); self.log.append(k)
    def put_object(self, Bucket, Key, Body): self.o[Key] = Body; self.log.append(Key)
    def get_object(self, Bucket, Key): return {"Body": io.BytesIO(self.o[Key])}
    def download_file(self, _, k, f): Path(f).write_bytes(self.o[k])
    def delete_object(self, Bucket, Key): del self.o[Key]

V = "docker/registry/v2/"
LAYER, TAG = V + "blobs/sha256/aa/aabb/data", V + "repositories/shop/_manifests/tags/1/current/link"
def put(root, k, body): (root / k).parent.mkdir(parents=True, exist_ok=True); (root / k).write_text(body)
def run(name, s3):
    (T / name).mkdir(exist_ok=True)
    with contextlib.redirect_stdout(io.StringIO()): sync.main(T / name, s3, "b")
    return {k: (T / name / k).read_text() for k in sync.files(T / name)}

s3 = S3(); s3.o["secrets/dump"] = b"x"
old = T / "old"; put(old, LAYER, "layer"); put(old, TAG, "sha256:aabb"); put(old, V + "repositories/shop/_uploads/u/data", "half")
a = run("old", s3)
assert s3.log.index("registry/" + LAYER) < s3.log.index("registry/" + TAG), "a layer goes up before its tag"
assert not any("_uploads" in k for k in s3.o)
s3.log.clear(); run("old", s3); assert "registry/" + LAYER not in s3.log, "a layer goes up once"
# A rebuilt server that has already built an image of its own
mine = V + "repositories/yon-ui/_manifests/tags/2/current/link"
put(T / "new", mine, "sha256:cc"); put(T / "new", TAG, "sha256:newer")
b = run("new", s3)
assert b == {**a, mine: "sha256:cc", TAG: "sha256:newer"}, "restored, and its own images kept"
assert s3.o["registry/" + TAG] == b"sha256:aabb", "a restore writes nothing to the bucket"
run("new", s3); assert s3.o["registry/" + mine] == b"sha256:cc", "the next run backs up again"
# The clean-up's deletions follow, and only under registry/
(T / "new" / TAG).unlink(); run("new", s3)
assert "registry/" + TAG not in s3.o and "secrets/dump" in s3.o
# Another server on the same bucket
put(T / "other", sync.MARK, "someone-else"); before = dict(s3.o)
try: run("other", s3); sys.exit("another server's bucket was accepted")
except SystemExit as e: assert "another server" in str(e), e
assert s3.o == before
PY
then echo "ok   images: backed up layers first, restored on a rebuilt server, another server's bucket refused"
else echo "FAIL images: sync.py"; FAILED=1; fi

# files.sh, with a stand-in restic: which copy a rebuilt server's new disk gets, and the swap
FILES=$(yq -s . clusters/server/addons/backups-files.yaml)
F=$T/files; mkdir -p "$F/bin" "$F/vol/pvc-new_shop_data" "$F/vol/pvc-u2_shop_other"
echo "$FILES" | yq -r '.[] | select(.kind == "ConfigMap") | .data["files.sh"]' > "$F/files.sh"
cat > "$F/bin/restic" <<'SH'
#!/usr/bin/env bash
echo "$PWD $*" >> "$F/log"
case "$1" in
  cat) exit "${CAT:-0}" ;;
  backup) [ "${PWD##*/}" != "${BROKEN:-}" ] ;;
  snapshots) case "$*" in *shop/data*) echo '[{"time":"1","tags":["shop/data","disk-old"],"id":"aaaa11","short_id":"aaaa"},{"time":"2","parent":"aaaa11","tags":["shop/data","disk-old"],"id":"bbbb11","short_id":"bbbb"},{"time":"3","tags":["shop/data","disk-new"],"id":"cccc11","short_id":"cccc"}]' ;; *) echo '[]' ;; esac ;;
  restore) mkdir "$4" && echo "from $2" > "$4/file" ;;
esac
SH
chmod +x "$F/bin/restic"; printf 'new shop data\nu2 shop other\ngone shop later\n' > "$F/list"
echo live > "$F/vol/pvc-new_shop_data/file"
files() { env PATH="$F/bin:$PATH" F="$F" BUCKET=b ENDPOINT=https://s3 LIST="$F/list" VOLUMES="$F/vol" "$@" sh "$F/files.sh" > "$F/out" 2>&1; }
files_ok() {
  files || return 1
  grep -q "pvc-new_shop_data backup . .*--tag shop/data --tag disk-new" "$F/log" && grep -q "forget --group-by host,tags" "$F/log" || return 1
  # One broken disk: the others are still saved, and the job fails
  : > "$F/log"; if files BROKEN=pvc-new_shop_data; then return 1; fi
  grep -q "pvc-u2_shop_other backup" "$F/log" || return 1
  # Can't open the repository: never make a new one, unless there is none
  : > "$F/log"; if files CAT=12 || grep -q " init" "$F/log"; then return 1; fi
  files CAT=10 && grep -q " init" "$F/log" || return 1
  files MODE=restore || return 1
  [ "$(cat "$F/vol/pvc-new_shop_data/file")" = "from bbbb" ] && [ "$(cat "$F"/vol/pvc-new_shop_data.before-restore-*/file)" = live ] || return 1
  # Again: nothing happens. By hand: that copy, that disk
  files MODE=restore && grep -q "shop/data: already restored" "$F/out" || return 1
  files MODE=restore VOLUME=shop/other SNAPSHOT=dddd && [ "$(cat "$F/vol/pvc-u2_shop_other/file")" = "from dddd" ] || return 1
  env -u BUCKET sh "$F/files.sh" | grep -q "backups off"
}
if files_ok; then echo "ok   files: every disk saved, a new disk gets the old one's newest copy, once"
else echo "FAIL files: files.sh"; FAILED=1; fi
check "files: the job may list claims and nothing else" \
  '.[] | select(.kind == "ClusterRole") | .rules == [{"apiGroups": [""], "resources": ["persistentvolumeclaims"], "verbs": ["list"]}]' "$FILES"

# A server has no homelab HDD: nothing under clusters/server may write there
if grep -rq '/mnt/hdd' clusters/server 2>/dev/null; then
  echo "FAIL nothing under clusters/server references /mnt/hdd"; FAILED=1
else
  echo "ok   nothing under clusters/server references /mnt/hdd"
fi

exit "$FAILED"
