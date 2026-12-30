# Server backups and restore

A business's server sends its backups off the box, to an S3-compatible bucket in
the business's own account (Hetzner Object Storage here; an on-prem S3 store works
the same, if it runs on another machine).

| What | How | Where in the bucket |
|---|---|---|
| `yon-pg` (Keycloak and every app DB) | barman-cloud plugin: WAL streamed continuously, base backup nightly 03:00 UTC, 30-day retention | `<SERVER_NAME>/` (default `yon-pg/`) |
| `yon-secrets` (every `yon secret set` source) | CronJob 03:30 UTC, gpg-encrypted to the operator's key | `secrets/yon-secrets-<date>.yaml.gpg` |
| App images (`yon-registry`) | CronJob 03:45 UTC, new layers only; images the nightly clean-up deleted go here too | `registry/` |
| App disks (`project.volumes`) | restic CronJob 04:00 UTC, encrypted, changes only, 30 daily copies per disk; the copies of a disk that is gone stay | `files/` |

Each server needs a bucket of its own. The images aren't encrypted by YON, and neither are the databases: keep the bucket private.

Manifests: `clusters/server/addons/backups-postgres.yaml`, `backups-secrets.yaml`, `backups-images.yaml`, `backups-files.yaml`.
Everything else is git (ArgoCD rebuilds it).

Disks are copied while the apps run. A database file on a disk (SQLite) may be caught mid-write and not open again: keep data that matters in Postgres.

## Set up (once per business)

1. In the business's Hetzner project: create an Object Storage bucket, and S3
   credentials for it. The endpoint is `https://<location>.your-objectstorage.com`
   (`fsn1`, `nbg1`, `hel1`).
2. On the operator's machine, make the encryption key. The private key never
   goes to the cluster or the bucket: keep the exported `.key.asc` in the
   password manager, offline.

   ```sh
   gpg --batch --passphrase '' --quick-gen-key "yon backups <business>" default default never
   gpg --armor --export "yon backups <business>" > yon-backups.pub.asc
   gpg --armor --export-secret-keys "yon backups <business>" > yon-backups.key.asc
   ```

3. Put the settings in `$YON_HOME/backup-s3/`, one file per Secret key. `yon up --target server` makes the `yon-backup-s3` Secret from them on every run. Without them it warns that backups are off, and the backup hook skips (the sync still passes):

   ```sh
   mkdir -p $YON_HOME/backup-s3 && cd $YON_HOME/backup-s3 && umask 077
   printf %s https://fsn1.your-objectstorage.com > ENDPOINT; printf %s <bucket> > BUCKET   # no trailing newline
   read -rsp 'access key: ' K; printf %s "$K" > ACCESS_KEY_ID
   read -rsp 'secret key: ' K; printf %s "$K" > ACCESS_SECRET_KEY
   cp /path/to/yon-backups.pub.asc GPG_PUBLIC_KEY
   ```

   `yon up` adds one more file, `RESTIC_PASSWORD`, which encrypts the disks' backup. Keep a copy in the password manager: without it, nobody can restore them.

   Added after the first bring-up? Run `yon up` again, then sync `root-server`: the hook reruns on every sync.
4. Expire old secrets dumps (the CronJob never deletes):

   ```sh
   aws s3api put-bucket-lifecycle-configuration --endpoint-url "$ENDPOINT" --bucket <bucket> \
     --lifecycle-configuration '{"Rules":[{"ID":"secrets-90d","Filter":{"Prefix":"secrets/"},"Status":"Enabled","Expiration":{"Days":90}}]}'
   ```

## Check it works

```sh
kubectl -n platform-db get cluster yon-pg \
  -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}'   # True
kubectl -n platform-db get objectstore yon-pg-backups -o jsonpath='{.status}'    # firstRecoverabilityPoint
kubectl -n platform-db get backups                                               # one per night
kubectl -n platform-db get jobs -l batch.kubernetes.io/cronjob-name=yon-secrets-backup
```

The first base backup is at 03:00; to take one now:

```sh
kubectl -n platform-db create -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: { name: yon-pg-now, namespace: platform-db }
spec:
  cluster: { name: yon-pg }
  method: plugin
  pluginConfiguration: { name: barman-cloud.cloudnative-pg.io }
EOF
kubectl -n platform-db wait backup/yon-pg-now --for=jsonpath='{.status.phase}'=completed --timeout=30m
```

## Restore Postgres

On a new server after `yon up --target server` (same `yon-backup-s3` Secret), or on
the old one. ArgoCD's fresh `yon-pg` tries to archive into the old archive and
barman refuses (`Expected empty archive`), so the backups stay untouched.
What the last few minutes before the loss wrote is gone: WAL leaves the server
every 5 minutes. Commands run from a checkout of this repo, with `yq` the jq wrapper `tests/` use.

```sh
# 1. The restored cluster archives under a new name (barman never writes into a non-empty archive).
#    OLD is the SERVER_NAME the backups were taken under (unset = yon-pg).
OLD=yon-pg NEW=yon-pg-$(date +%Y%m%d%H%M)
kubectl -n platform-db patch secret yon-backup-s3 --type merge -p "{\"stringData\":{\"SERVER_NAME\":\"$NEW\"}}"
# 2. Stop the root app re-creating an empty yon-pg mid-restore
kubectl -n argocd patch application root --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
kubectl -n platform-db delete cluster yon-pg --wait
#    Its pod would hang for 30 minutes: the account it signs off with went with the cluster.
#    Nothing in this database is kept.
kubectl -n platform-db delete pod yon-pg-1 --grace-period=0 --force
# 3. The git manifest plus a recovery bootstrap from the bucket (latest point; for a
#    point in time add  | .spec.bootstrap.recovery.recoveryTarget = {targetTime: "2026-12-18 10:00:00+00"})
yq -y --arg old "$OLD" --arg new "$NEW" '
  .spec.bootstrap = {recovery: {source: "origin"}}
  | .spec.externalClusters = [{name: "origin", plugin: {name: "barman-cloud.cloudnative-pg.io", parameters: {barmanObjectName: "yon-pg-backups", serverName: $old}}}]
  | .spec.plugins = [{name: "barman-cloud.cloudnative-pg.io", isWALArchiver: true, parameters: {barmanObjectName: "yon-pg-backups", serverName: $new}}]' \
  addons/infra/cnpg-cluster.yaml | kubectl apply --server-side --field-manager=yon-restore -f -
kubectl -n platform-db wait --for=condition=Ready cluster/yon-pg --timeout=30m
# 4. Give the restored roles the passwords this server's apps use: the backup holds
#    the old server's. "Role does not exist" is an app newer than the backup:
#    Crossplane makes its database again, empty, within 10 minutes.
kubectl -n crossplane-system get secrets -o json | jq -r '.items[] | select(.metadata.name | endswith("-role"))
  | .data | map_values(@base64d) | "ALTER ROLE \"\(.username)\" PASSWORD '"'\\(.password)'"';"' \
  | kubectl -n platform-db exec -i yon-pg-1 -c postgres -- psql -q
# 5. Keycloak held connections to the old database, and yon up waits for it
kubectl -n keycloak rollout restart deploy && kubectl -n keycloak rollout status deploy --timeout=10m
# 6. Auto-sync back on: yon up re-applies the server roots (clusters/server.yaml, filled in by kind-up)
yon up --target server
# 7. Under the new name there is no base backup yet, and no restore without one
kubectl -n platform-db create -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: { generateName: yon-pg-restored-, namespace: platform-db }
spec:
  cluster: { name: yon-pg }
  method: plugin
  pluginConfiguration: { name: barman-cloud.cloudnative-pg.io }
EOF
kubectl -n platform-db get backups -w   # until it says completed
```

An app that doesn't reconnect by itself needs a restart too. The superuser password
follows the cluster's `yon-pg-superuser` Secret, not the backup, so a new server's
`yon up` password works.

## Restore app images

On a new server, run the backup job once. It finds an empty registry beside a
bucket that has images, so it restores them instead of backing up:

```sh
kubectl -n yon-system create job --from=cronjob/registry-backup registry-restore
kubectl -n yon-system wait --for=condition=Complete job/registry-restore --timeout=30m
kubectl -n yon-system logs job/registry-restore   # new registry: restored <n> files
```

Apps stuck in `ImagePullBackOff` start within five minutes. Without this step the
nightly run does the same.

## Restore app disks

On a new server, once the apps' images are back. `$YON_HOME/backup-s3/RESTIC_PASSWORD` must be the old server's before `yon up`. This gives every new disk the newest copy of the one it replaces:

```sh
files() { # job-name NAME=value...
  kubectl -n yon-system create job "$1" --from=cronjob/app-files-backup --dry-run=client -o yaml \
    | kubectl set env --local -f - -o yaml --containers=restic "${@:2}" | kubectl create -f -
  kubectl -n yon-system wait --for=condition=Complete "job/$1" --timeout=30m
  kubectl -n yon-system logs "job/$1" -c restic
}
files files-restore MODE=restore
kubectl -n <project> rollout restart deploy   # each project it names
```

Until that restart an app keeps using its empty disk, and what it writes there is not kept. "No disk yet" means the app hasn't started once: run it again under another job name when it has.

One disk, from an older copy, on any server. The nightly job's log lists the copies:

```sh
files files-restore-1 MODE=restore VOLUME=<project>/<volume> SNAPSHOT=<id>
```

The files a restore replaced stay beside the disk, in `/var/lib/rancher/k3s/storage/*.before-restore-*` on the server. Delete them once the app is right.

## Restore secrets

On the operator's machine, with the private key imported
(`gpg --import yon-backups.key.asc`) and the bucket's keys in `AWS_*`:

```sh
aws s3 cp --endpoint-url "$ENDPOINT" s3://<bucket>/secrets/yon-secrets-<date>.yaml.gpg .
gpg --batch --quiet --decrypt yon-secrets-<date>.yaml.gpg \
  | yq -y 'del(.items[].metadata | .uid, .resourceVersion, .creationTimestamp, .managedFields)' \
  | kubectl apply --server-side -f -
```

ESO picks the sources up on its next refresh and recreates every service's
`<service>-secrets`.
