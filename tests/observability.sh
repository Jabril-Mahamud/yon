#!/usr/bin/env bash
set -euo pipefail
# Static checks that logs reach Loki, traces reach Tempo, and Grafana reads both.
# Needs yq (the jq wrapper). Static only: never talks to a cluster.
cd "$(dirname "$0")/.."

FAILED=0
ALLOY=$(cat addons/alloy.yaml 2>/dev/null || true)
KPS=$(cat addons/kube-prometheus-stack.yaml)
TEMPO=$(cat addons/tempo.yaml 2>/dev/null || true)
LOKI=$(cat addons/loki.yaml 2>/dev/null || true)
RULES=$(cat addons/infra/platform-alerts.yaml 2>/dev/null || true)
MONITORS=$(cat addons/infra/platform-monitors.yaml 2>/dev/null || true)

check() { # description jq-expr yaml
  if echo "$3" | yq -e "$2" >/dev/null 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"; FAILED=1
  fi
}

VALUES='.spec.source.helm.valuesObject'
check "alloy Application from grafana charts" \
  '.kind == "Application" and .spec.source.chart == "alloy" and .spec.source.repoURL == "https://grafana.github.io/helm-charts"' "$ALLOY"
check "alloy pinned to a chart version" \
  '.spec.source.targetRevision | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")' "$ALLOY"
check "alloy syncs after loki (wave 5)" \
  '.metadata.annotations["argocd.argoproj.io/sync-wave"] == "5"' "$ALLOY"
check "alloy is a single-replica deployment (API tailing would duplicate per node)" \
  "$VALUES.controller.type == \"deployment\" and $VALUES.controller.replicas == 1" "$ALLOY"
# 256Mi left no room for its ~140Mi of binary pages once the anon heap grew: it
# refaulted them off the HDD-backed overlay (92GB read) and starved the disk.
check "alloy memory limit leaves room for its binary's page cache (768Mi)" \
  "$VALUES.alloy.resources.limits.memory == \"768Mi\"" "$ALLOY"
check "alloy tails pods via the API" \
  "$VALUES.alloy.configMap.content | test(\"loki.source.kubernetes\")" "$ALLOY"
check "alloy labels streams by namespace" \
  "$VALUES.alloy.configMap.content | test(\"target_label *= *\\\"namespace\\\"\")" "$ALLOY"
check "alloy pushes to loki-gateway" \
  "$VALUES.alloy.configMap.content | test(\"http://loki-gateway.loki.svc/loki/api/v1/push\")" "$ALLOY"
# At 512Mi grafana sat at its limit refaulting its own pages off the HDD (~14MB/s).
check "grafana memory limit leaves room for its page cache (1Gi)" \
  "$VALUES.grafana.resources.limits.memory == \"1Gi\"" "$KPS"
# Under HDD starvation /-/healthy times out with the whole node, not Prometheus:
# the default 30s liveness budget restarted it 14x on 2026-11-10. WAL replay
# itself took 2-3s; the operator's own startupProbe already allows 15 min.
check "prometheus liveness tolerates a starved node (10s timeout, >=5 min of failures)" \
  "$VALUES.prometheus.prometheusSpec.containers[] | select(.name == \"prometheus\") | .livenessProbe | .timeoutSeconds >= 10 and .failureThreshold * 5 >= 300" "$KPS"
# At 1Gi it sat at its limit with ~57Mi of page cache, refaulting its TSDB and
# binary off the HDD (2026-11-13).
check "prometheus memory limit leaves room for its page cache (2Gi)" \
  "$VALUES.prometheus.prometheusSpec.resources.limits.memory == \"2Gi\"" "$KPS"
check "grafana has a Loki datasource on loki-gateway" \
  "$VALUES.grafana.additionalDataSources[] | select(.type == \"loki\") | .url == \"http://loki-gateway.loki.svc\"" "$KPS"
check "tempo Application from grafana charts" \
  '.kind == "Application" and .spec.source.chart == "tempo" and .spec.source.repoURL == "https://grafana.github.io/helm-charts"' "$TEMPO"
check "tempo pinned to a chart version" \
  '.spec.source.targetRevision | test("^[0-9]+\\.[0-9]+\\.[0-9]+$")' "$TEMPO"
check "tempo image has the fix for GHSA-p4r4-xvrq-gvmc (2.9.2+; the chart's own is 2.9.0)" \
  "$VALUES.tempo.tag | test(\"^2\\\\.9\\\\.([2-9]|[1-9][0-9])$\")" "$TEMPO"
check "tempo syncs with the other backends (wave 4)" \
  '.metadata.annotations["argocd.argoproj.io/sync-wave"] == "4"' "$TEMPO"
# 512Mi OOMKilled tempo ~23 times in 5 days (peak working set 535MB, 2026-11-30)
check "tempo has 1Gi of memory" \
  "$VALUES.tempo.resources.limits.memory == \"1Gi\"" "$TEMPO"
# Traces and logs used to sit on emptyDirs and vanished on every restart.
check "tempo keeps traces on a PVC with a retention" \
  "$VALUES.persistence.enabled == true and ($VALUES.tempo.retention | test(\"h$\"))" "$TEMPO"
check "loki keeps logs on a PVC (no emptyDir at /var/loki)" \
  "$VALUES.singleBinary.persistence.enabled == true and ($VALUES.singleBinary.extraVolumes // [] | length) == 0" "$LOKI"
check "loki deletes logs past a retention period" \
  "$VALUES.loki.compactor.retention_enabled == true and ($VALUES.loki.limits_config.retention_period | test(\"h$\"))" "$LOKI"
# local-path ignores claim sizes, so retentionSize is what bounds the disk.
check "prometheus keeps a week of metrics on a PVC, capped by size" \
  "$VALUES.prometheus.prometheusSpec | .retention == \"7d\" and .retentionSize == \"3GB\" and .storageSpec.volumeClaimTemplate.spec.resources.requests.storage != null" "$KPS"
check "prometheus scrapes every ServiceMonitor/PodMonitor, not only the chart's" \
  "$VALUES.prometheus.prometheusSpec | .serviceMonitorSelectorNilUsesHelmValues == false and .podMonitorSelectorNilUsesHelmValues == false" "$KPS"
# k3s embeds them: the chart's monitors fire *Down alerts forever.
check "no monitors for control-plane parts k3s doesn't expose" \
  "$VALUES | [.kubeControllerManager.enabled, .kubeScheduler.enabled, .kubeProxy.enabled, .kubeEtcd.enabled] == [false, false, false, false]" "$KPS"
check "alertmanager on, routes picked up from labelled AlertmanagerConfigs" \
  "$VALUES.alertmanager | .enabled == true and .alertmanagerSpec.alertmanagerConfigSelector.matchLabels[\"yon.dev/alertmanager\"] == \"true\"" "$KPS"
check "alertmanager keeps its notification log on a PVC, so a restart doesn't re-post" \
  "$VALUES.alertmanager.alertmanagerSpec.storage.volumeClaimTemplate.spec.resources.requests.storage != null" "$KPS"
check "grafana has a Tempo datasource on port 3200" \
  "$VALUES.grafana.additionalDataSources[] | select(.type == \"tempo\") | .url == \"http://tempo.tempo.svc:3200\"" "$KPS"
check "grafana's Tempo datasource has a fixed uid and links traces to Loki" \
  "$VALUES.grafana.additionalDataSources[] | select(.type == \"tempo\") | .uid == \"tempo\" and .jsonData.tracesToLogsV2.datasourceUid == \"loki\"" "$KPS"

# One GPU can serve several workloads: VRAM use over time is the
# evidence for a model that failed to load (a handful of series per card).
check "node-exporter reads the GPU's VRAM (drm collector), keeping the chart's filesystem excludes" \
  "$VALUES[\"prometheus-node-exporter\"].extraArgs | index(\"--collector.drm\") != null and any(startswith(\"--collector.filesystem.mount-points-exclude=\")) and any(startswith(\"--collector.filesystem.fs-types-exclude=\"))" "$KPS"

# Events live an hour in the API server: a project-guard
# denial was gone before anyone looked. In Loki they last the retention.
check "alloy ships kubernetes events to loki, typed and kinded" \
  "$VALUES.alloy.configMap.content | test(\"loki.source.kubernetes_events\") and test(\"job_name *= *\\\"kubernetes-events\\\"\") and test(\"values *= *\\\\{ *type *= *\\\"\\\", *kind *= *\\\"\\\" *\\\\}\")" "$ALLOY"
check "alloy labels pod logs by app and cronjob" \
  "$VALUES.alloy.configMap.content | test(\"target_label *= *\\\"app\\\"\") and test(\"target_label *= *\\\"cronjob\\\"\")" "$ALLOY"
# An emptyDir loses positions with the pod: events and the journal would be
# re-sent (or skipped) on every restart.
check "alloy keeps positions on a hostPath, one pod at a time" \
  "$VALUES | (.alloy.mounts.extra[] | select(.mountPath == \"/var/lib/alloy\") | .name) as \$n | (.alloy.storagePath | startswith(\"/var/lib/alloy/\")) and (.controller.volumes.extra[] | select(.name == \$n) | .hostPath.path == \"/var/lib/alloy\") and .controller.updateStrategy.rollingUpdate.maxSurge == 0" "$ALLOY"
check "alloy reads the host journal read-only, and no smart-report files (the CronJob logs to stdout)" \
  "$VALUES | ([.alloy.mounts.extra[] | select(.readOnly == true) | .mountPath] | index(\"/var/log/journal\") != null) and ([.. | strings | select(test(\"/var/log/smart-report\"))] == [])" "$ALLOY"
check "alloy keeps every journal line of k3s, warnings from the rest" \
  "$VALUES.alloy.configMap.content | test(\"loki.source.journal\") and test(\"job *= *\\\"host-journal\\\"\") and (test(\"k3s\\\\|\") and test(\";\\\\[0-4\\\\]\"))" "$ALLOY"
check "alloy names journal streams by unit (service_name) and maps priority to level, so Drilldown lists them" \
  "$VALUES.alloy.configMap.content | test(\"target_label *= *\\\"service_name\\\"\") and test(\"target_label *= *\\\"level\\\"\")" "$ALLOY"
# The 2026-11-26 03:46 internet outage was only "NetworkManager state is now
# CONNECTED_SITE", an info line: keep the uplink's units whole, minus pod veth churn.
check "alloy keeps the host's network uplink and DNS (NetworkManager, wpa_supplicant, resolved), minus veth churn" \
  "$VALUES.alloy.configMap.content | test(\"NetworkManager\\\\|wpa_supplicant\\\\|systemd-resolved\") and test(\"selector *= .*NetworkManager.*veth.*\\n *action *= *\\\"drop\\\"\")" "$ALLOY"
check "alloy drops ufw's blocked-packet warnings" \
  "$VALUES.alloy.configMap.content | test(\"stage.drop[^}]*UFW BLOCK\")" "$ALLOY"

# Platform alerts: they only reach Discord with a severity, and only help an
# agent with a summary saying where to look.
check "platform rules: a PrometheusRule in monitoring" \
  '.kind == "PrometheusRule" and .metadata.namespace == "monitoring"' "$RULES"
check "platform rules: every alert has severity warning or critical and a summary" \
  '[.spec.groups[].rules[] | select(.alert) | (.labels.severity | test("^(warning|critical)$")) and (.annotations.summary | length > 0)] | all' "$RULES"
# TargetDown needs an up == 0 series; a deleted pod leaves none.
check "platform rules: loki, alloy, alertmanager, grafana, tempo down alert even when the target is gone" \
  '[.spec.groups[].rules[] | select(.alert | test("^(LokiDown|AlloyDown|AlertmanagerDown|GrafanaDown|TempoDown)$")) | .expr | test("^absent\\(up\\{.*\\} == 1\\)$")] | length == 5 and all' "$RULES"
check "platform rules: alloy dropping logs and loki receiving none alert" \
  '[.spec.groups[].rules[].alert] | contains(["AlloyDroppingLogs", "LokiIngestStalled"])' "$RULES"
# A denial's series was born at 11 inside one scrape: increase()
# alone never fired.
check "platform rules: counter alerts also fire on a counter's first appearance" \
  '[.spec.groups[].rules[] | select(.alert == "ProjectGuardDenied" or .alert == "ArgoAppSyncFailed") | .expr | test("unless") and test("offset 15m")] | length == 2 and all' "$RULES"
check "platform rules: argocd, cert-manager, external-secrets, crossplane, cnpg, coredns, ingress" \
  '[.spec.groups[].rules[].alert] | contains(["ArgoAppOutOfSync", "ArgoAppUnhealthy", "CertificateNotReady", "ExternalSecretNotReady", "CrossplaneResourceNotReady", "PostgresDown", "CoreDNSDown", "IngressDown"])' "$RULES"
check "platform rules: OOMKilled, image pull and config errors, stuck Pending, CronJobs without a success" \
  '[.spec.groups[].rules[].alert] | contains(["ContainerOOMKilled", "ContainerCannotStart", "PodStuckPending", "CronJobNoRecentSuccess"])' "$RULES"
# 2026-12-09: three nightly jobs failed once each and posted KubeJobFailed plus
# CronJobNoRecentSuccess to Discord for ~24h; one failure, one alert.
check "platform rules: CronJobNoRecentSuccess stays quiet while a failed Job already alerts" \
  '.spec.groups[].rules[] | select(.alert == "CronJobNoRecentSuccess") | .expr | test("unless on \\(namespace, cronjob\\)") and test("kube_job_status_failed")' "$RULES"
# 2026-12-15: smart-report-monthly (the 1st, 07:00) fired 26h after a hand run;
# only a run that came due since the last success counts.
check "platform rules: CronJobNoRecentSuccess waits for a run due since the last success" \
  '.spec.groups[].rules[] | select(.alert == "CronJobNoRecentSuccess") | .expr | test("kube_cronjob_status_last_schedule_time") and test("kube_cronjob_next_schedule_time")' "$RULES"
# 2026-12-10: the repo PAT expired, every app went sync Unknown and nothing posted.
check "platform rules: ArgoRepoUnreachable is critical when many apps can't compare" \
  '.spec.groups[].rules[] | select(.alert == "ArgoRepoUnreachable") | (.labels.severity == "critical") and (.expr | test("Unknown"))' "$RULES"
# A pull alternates ErrImagePull/ImagePullBackOff: grouping by reason reset
# for: on every flip (seen with a missing localhost:5001 tag).
check "platform rules: ContainerCannotStart doesn't group by the flapping reason" \
  '.spec.groups[].rules[] | select(.alert == "ContainerCannotStart") | .expr | test("by \\(namespace, pod, container\\)")' "$RULES"
# The controllers' own metrics are mostly controller-runtime noise.
check "platform monitors: argocd, external-secrets, provider-sql scraped, keeping only named metrics" \
  '[.metadata.name] | IN(["argocd-application-controller"], ["external-secrets"], ["provider-sql"])' "$MONITORS"
check "platform monitors: every endpoint keeps an explicit metric list" \
  '.spec.podMetricsEndpoints | all(.metricRelabelings[0].action == "keep")' "$MONITORS"

# Every platform alert is explained where an agent looks first.
RUNBOOK=docs/agents/debugging-platform.md
if [[ -f $RUNBOOK ]] && missing=$(echo "$RULES" | yq -r '.spec.groups[].rules[].alert' | while read -r a; do grep -q "$a" "$RUNBOOK" || echo "$a"; done) && [[ -z $missing ]]; then
  echo "ok   platform runbook exists and names every platform alert"
else
  echo "FAIL platform runbook exists and names every platform alert (missing: ${missing:-the file})"; FAILED=1
fi

exit $FAILED
