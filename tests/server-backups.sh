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

# A server has no homelab HDD: nothing under clusters/server may write there
if grep -rq '/mnt/hdd' clusters/server 2>/dev/null; then
  echo "FAIL nothing under clusters/server references /mnt/hdd"; FAILED=1
else
  echo "ok   nothing under clusters/server references /mnt/hdd"
fi

exit "$FAILED"
