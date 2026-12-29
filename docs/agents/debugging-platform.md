# Debugging the platform (for agents)

The cluster and its shared plumbing: k3s, ArgoCD, CoreDNS, ingress-nginx,
cert-manager, ExternalSecrets, Crossplane provider-sql, CNPG `yon-pg`,
project-guard, the registry, the observability stack, and the host under them.

Rule of thumb: the failure is usually over by the time you look. Don't start
from `kubectl get events` (kept ~1h) or `kubectl logs` (gone with the pod):
start from Loki and Prometheus, which keep a week.

## Reach the APIs (from the host)

```sh
export KUBECONFIG=~/.kube/config
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090 &
kubectl -n monitoring port-forward svc/kube-prometheus-stack-alertmanager 9093 &
kubectl -n loki port-forward svc/loki-gateway 3100:80 &
kubectl -n tempo port-forward svc/tempo 3200 &
P=localhost:9090/api/v1 L=localhost:3100/loki/api/v1 A=localhost:9093/api/v2
# Loki has a tenant per platform: name every one to search them all (curl -H below)
```

Grafana: `https://grafana.yon.localhost` (Keycloak login). ArgoCD:
`https://argocd.yon.localhost`, or `kubectl -n argocd get applications`.

```sh
# Loki: always give a window; default is the last hour
curl -sG -H "X-Scope-OrgID: yon|sandbox" $L/query_range --data-urlencode 'query={job="kubernetes-events", type="Warning"}' \
  --data-urlencode start=2026-11-26T01:00:00Z --data-urlencode end=2026-11-26T03:00:00Z \
  --data-urlencode limit=200 | jq -r '.data.result[] | .values[] | .[1]'
# Prometheus: what fired, and when (ALERTS history lasts the 7d retention)
curl -s $P/query_range --data-urlencode 'query=ALERTS{alertstate="firing"}' \
  --data-urlencode start=... --data-urlencode end=... --data-urlencode step=300 \
  | jq -r '.data.result[] | "\(.metric.alertname) \(.metric.namespace // "") \(.values[0][0]|todate) -> \(.values[-1][0]|todate)"'
# Alertmanager: what is firing now, and its state
curl -s $A/alerts | jq -r '.[] | .labels.alertname + " " + .status.state'
kubectl -n monitoring logs alertmanager-kube-prometheus-stack-alertmanager-0 -c alertmanager | grep -i notify
```

## What is in Loki

| Stream | Labels | What |
|---|---|---|
| `{namespace, pod, container, app, cronjob}` | `app` = `app.kubernetes.io/name` or `app`; `cronjob` on CronJob runs | every container's stdout/stderr, kept after the pod is gone |
| `{job="kubernetes-events"}` | `namespace`, `type` (Normal/Warning), `kind` (Pod, Job, ReplicaSet, Application, ExternalSecret, Certificate, ...) | every Kubernetes event, JSON: `\| json` gives `name`, `reason`, `msg`, `count`, `reportingcontroller` |
| `{job="host-journal"}` | `unit` (`k3s.service`, `smartd.service`, `kernel`, user units by name), `priority` (0 emerg .. 7 debug) | all lines of k3s, containerd, smartd and the uplink (NetworkManager minus pod veth/bridge churn, wpa_supplicant, systemd-resolved); priority <= 4 from every other unit; ufw BLOCK lines dropped |

Alloy keeps read positions in `/var/lib/alloy` on the host, so after a k3s
outage the journal entries written during it arrive once Alloy is back. The
host's own `journalctl` keeps more than Loki's week if you're on the host.

## Queries per component

```logql
# Why did a pod not start / get killed / not schedule
{job="kubernetes-events", namespace="<ns>"} |= "<pod or workload name>"
{job="kubernetes-events", type="Warning"} | json | reason=~"FailedCreate|FailedMount|FailedScheduling|BackOff|Failed|Evicted|OOMKilling|BackoffLimitExceeded"
# project-guard denials (which pod, which hostPath/hostPort, which namespace)
{job="kubernetes-events", type="Warning"} |= "yon-project-guard"
# ArgoCD: sync history and failures per app
{job="kubernetes-events", kind="Application"} | json | name="<app>"
{namespace="argocd", container="application-controller"} |= "<app>" |~ "(?i)error|fail"
{namespace="argocd", container="repo-server"} |~ "level=error"          # git/helm fetch, render errors
# ExternalSecrets / cert-manager / Crossplane
{job="kubernetes-events", kind="ExternalSecret", type="Warning"}
{job="kubernetes-events", kind=~"Certificate|CertificateRequest|Order", type="Warning"}
{job="kubernetes-events", type="Warning"} |~ "CannotCreateExternalResource|CannotObserveExternalResource|CannotUpdateExternalResource|CannotConnectToProvider"
{namespace="crossplane-system"} |~ "(?i)error"
# CNPG yon-pg
{namespace="platform-db"} |~ "(?i)error|fatal|panic"
# CoreDNS / ingress-nginx / registry
{namespace="kube-system", container="coredns"} |= "[ERROR]"
{namespace="ingress-nginx"} |~ "\\[error\\]|level=error"
{namespace="registry"}
# Host
{job="host-journal", unit="k3s.service"} |~ "(?i)error|fail|evict|pressure"
{job="host-journal"} |= "Failed with result"                             # any unit that failed
{job="host-journal", unit="kernel"} |~ "Out of memory|I/O error|amdgpu"   # global OOM: check gpu_active in the Mem-Info dump vs node_drm_memory_gtt_used_bytes
{job="host-journal", unit="NetworkManager.service"} |= "state is now"     # CONNECTED_SITE = LAN up, no internet; CONNECTED_GLOBAL = back
{job="host-journal", unit=~"wpa_supplicant.service|NetworkManager.service"} |~ "disconnected|no lease|new lease"   # Wi-Fi drops
```

```promql
argocd_app_info{sync_status!="Synced"}            # or health_status!="Healthy"
argocd_app_sync_total{phase=~"Error|Failed"}
apiserver_validating_admission_policy_check_total{job="apiserver", enforcement_action="deny"}
externalsecret_status_condition{condition="Ready", status="False"} == 1
crossplane_managed_resource_exists - crossplane_managed_resource_ready   # per gvk
certmanager_certificate_ready_status{condition="False"} == 1
cnpg_collector_up{namespace="platform-db"}
sum(rate(coredns_dns_responses_total{rcode="SERVFAIL"}[10m])) / sum(rate(coredns_dns_responses_total[10m]))
kube_pod_container_status_last_terminated_reason{reason="OOMKilled"}
kube_pod_container_status_waiting_reason
time() - kube_cronjob_status_last_successful_time
node_filesystem_avail_bytes{mountpoint=~"/"}
up == 0
```

## Alerts

Prometheus (`addons/infra/platform-alerts.yaml`, plus the kube-prometheus-stack
defaults such as KubePodCrashLooping, KubeJobFailed, KubeNodePressure,
NodeFilesystemSpaceFillingUp) fire in Prometheus and Grafana; where they post
is each install's AlertmanagerConfig. Alertmanager keeps its notification log on
a PVC, so a restart doesn't re-post what's firing. Each summary or description
names the query to run next.

| Alert | Means |
|---|---|
| LokiDown, AlloyDown, TempoDown, GrafanaDown, AlertmanagerDown | that component has no healthy target (also when its pod is gone) |
| AlloyDroppingLogs | Loki rejected or was unreachable; Alloy logs the reason (`entry too far behind` is a one-off after positions reset) |
| LokiIngestStalled | Loki up but receiving nothing |
| ArgoAppOutOfSync, ArgoAppUnhealthy, ArgoAppSyncFailed | per app; OutOfSync `Unknown` across every app at once = ArgoCD can't reach GitHub (DNS, network) |
| ArgoRepoUnreachable | 3+ apps sync `Unknown`: ArgoCD can't read git. `authentication required` in the condition = the `yon-repo-creds` PAT expired (gotcha 17): new token into `$YON_HOME/github-token`, then patch the secret's `password`. Otherwise DNS/network. Mutes the per-app ArgoAppOutOfSync |
| ProjectGuardDenied | yon-project-guard refused a pod; details only in the events stream |
| CertificateNotReady, CertificateExpiringSoon, ExternalSecretNotReady, CrossplaneResourceNotReady | the named controller's object isn't converging |
| PostgresDown | yon-pg (Keycloak and every service DB) |
| CoreDNSDown, CoreDNSServfails, IngressNginxDown | cluster DNS / front door |
| ContainerOOMKilled, ContainerCannotStart, PodStuckPending, CronJobNoRecentSuccess | generic workload failures, any namespace |

If nothing was delivered, check Alertmanager's log for `Notify attempt failed`
(DNS or network: it shares the cluster's resolver) and `ALERTS` in Prometheus,
which records firing alerts whether or not they were delivered.

## Where state lives

- yon-pg: CNPG Cluster `platform-db/yon-pg` (PVC on local-path)
- local-path PVCs (Loki, Prometheus, Tempo, yon-pg): under the k3s data-dir
- k3s config: `/etc/rancher/k3s/config.yaml`; service `k3s.service`
  (`journalctl -u k3s` on the host, or the host-journal stream)

## Known failure signatures

- **Upstream DNS flapping**: CoreDNSServfails, `[ERROR] plugin/errors: ... read
  udp ...:53: i/o timeout` in coredns, every ArgoCD app `Unknown` with `lookup
  github.com ... server misbehaving` in repo-server, Alertmanager `Notify attempt
  failed ... lookup`. CoreDNS forwards to the host's upstreams, so check the host.
- **Internet outage**: NetworkManager `state is now CONNECTED_SITE`, then
  `CONNECTED_GLOBAL`. Often too short for CoreDNSServfails (15m): search, don't
  wait for an alert.
- **project-guard denial**: only `FailedCreate` events on the ReplicaSet/Job name
  the pod and the refused path; the deny counter appears already at its burst
  size, so it alerts via the `unless ... offset 15m` arm.
- **Alloy restart with fresh positions**: `entry too far behind` drops for old
  pod lines; harmless, one-off.
- **ArgoCD sync stuck on a bad revision**: a failed auto-sync retries the
  revision it started on; after fixing, terminate the operation
  (`kubectl -n argocd patch application <app> --type merge -p '{"status":{"operationState":{"phase":"Terminating"}}}'`).
  Server-side apply can't drop API-server defaults: `spec.strategy.rollingUpdate:
  Forbidden ... Recreate` came from switching a live Deployment to Recreate.
- **Slow disk**: probe timeouts across many pods at once, NodeDiskIOSaturation,
  NodeMemoryMajorPagesFaults; see the limits comments in `addons/*.yaml`.

## Not covered

- The whole machine down: nothing inside the cluster reports that.
- The registry has no metrics: failures show as ContainerCannotStart on
  `localhost:5001/...` images.
