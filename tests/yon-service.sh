#!/usr/bin/env bash
set -euo pipefail
# Lint and template assertions for charts/yon-service.
# Needs helm and yq (the jq wrapper: `yq -s` slurps every rendered doc).
cd "$(dirname "$0")/.."

CHART=charts/yon-service
FIX=tests/fixtures
FAILED=0

render() { # fixture-name -> rendered manifests on stdout
  helm template "$1" "$CHART" -f "$FIX/$1/service.yaml" -f "$FIX/$1/local/values.yaml"
}

check() { # description jq-expression [docs] (must be true over the slurped docs)
  if echo "${3:-$OUT}" | yq -s -e "$2" >/dev/null 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"; FAILED=1
  fi
}

must_fail() { # description expected-error helm-template-args...
  local desc=$1 want=$2; shift 2
  local err
  if err=$(helm template x "$CHART" "$@" 2>&1); then
    echo "FAIL $desc (rendered)"; FAILED=1
  elif [[ $err == *"$want"* ]]; then
    echo "ok   $desc"
  else
    echo "FAIL $desc (got: $err)"; FAILED=1
  fi
}

helm lint "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" >/dev/null && echo "ok   helm lint"

# Step 1: single container, brief's example
OUT=$(render hello)
for k in Namespace Deployment Service Ingress ExternalSecret YonPostgres; do
  check "hello renders $k" "any(.[]; .kind == \"$k\")"
done
check "namespaced objects land in hello" \
  '[.[] | select(.kind != "Namespace") | .metadata.namespace] | all(. == "hello")'
check "every object labelled name + managed-by" \
  'all(.[]; .metadata.labels["app.kubernetes.io/name"] == "hello" and .metadata.labels["app.kubernetes.io/managed-by"] == "yon")'
check "pod templates labelled managed-by yon (the UI lists pods by it)" \
  '[.[] | select(.kind == "Deployment") | .spec.template.metadata.labels["app.kubernetes.io/managed-by"]] | length > 0 and all(. == "yon")'
check "no instance label in any selector" \
  '[.[] | (.spec.selector.matchLabels // .spec.selector // {}) | keys[]] | all(. != "app.kubernetes.io/instance")'
check "container port defaults from service port" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].ports == [{"name":"http","containerPort":8000,"protocol":"TCP"}]'
check "image from env values" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].image == "yon-hello:local"'
check "probes default to the first port" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0] | .readinessProbe.tcpSocket.port == "http" and .livenessProbe.tcpSocket.port == "http"'
# Liveness alone kills anything that takes >30s to listen (a DB wait, a cold
# HDD): uptime-kuma, flaresolverr and journalist each crash-looped on it
check "default startupProbe allows a 300s start before liveness" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].startupProbe | .tcpSocket.port == "http" and .periodSeconds * .failureThreshold >= 300'
# A loopback-only container (registry, yon-ui's api) overrides liveness because
# tcp probes hit the pod IP: the startup probe must follow it, or it never passes
OUT=$(helm template hello "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" \
  --set-json 'service.deployment.containers.app.livenessProbe={"httpGet":{"host":"127.0.0.1","port":8000,"path":"/"},"periodSeconds":5}')
check "default startupProbe follows an overridden livenessProbe" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0] | .startupProbe.httpGet.host == "127.0.0.1" and (.startupProbe | has("tcpSocket") | not) and .startupProbe.periodSeconds * .startupProbe.failureThreshold >= 300 and .livenessProbe.periodSeconds == 5 and (.livenessProbe | has("failureThreshold") | not)'
OUT=$(render hello)
check "envFrom the synced secrets" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].envFrom == [{"secretRef":{"name":"hello-secrets"}}]'
check "PG env from the db secret" \
  '.[] | select(.kind == "Deployment") | [.spec.template.spec.containers[0].env[] | select(.name == "PGHOST") | .valueFrom.secretKeyRef] == [{"name":"hello-db","key":"endpoint"}]'
check "ingress host has the port stripped" \
  '.[] | select(.kind == "Ingress") | .spec.rules[0].host == "hello.yon.localhost"'
check "ingress serves TLS for the stripped host from <service>-tls" \
  '.[] | select(.kind == "Ingress") | .spec.tls == [{"hosts":["hello.yon.localhost"],"secretName":"hello-tls"}]'
check "cert-manager issues the ingress cert from the YON CA" \
  '.[] | select(.kind == "Ingress") | .metadata.annotations["cert-manager.io/cluster-issuer"] == "yon-ca"'
check "single port routes /" \
  '.[] | select(.kind == "Ingress") | .spec.rules[0].http.paths == [{"path":"/","pathType":"Prefix","backend":{"service":{"name":"hello","port":{"name":"http"}}}}]'
check "ExternalSecret pulls each listed key from <service>-secrets" \
  '.[] | select(.kind == "ExternalSecret") | .spec.data == [{"secretKey":"APP_JWT_SECRET","remoteRef":{"key":"hello-secrets","property":"APP_JWT_SECRET"}}]'
check "postgres: its namespace is let through to the shared Postgres (allow-db-clients)" \
  '.[] | select(.kind == "Namespace") | .metadata.labels["yon.dev/postgres"] == "true"'
check "postgres is a YonPostgres claim, not raw provider-sql resources" \
  'all(.[]; .kind != "Database" and .kind != "Role") and ([.[] | select(.kind == "YonPostgres") | .apiVersion] == ["yon.dev/v1alpha1"])'
check "claim names the database after the service" \
  '.[] | select(.kind == "YonPostgres") | .metadata.name == "hello" and .spec.databaseName == "hello"'
check "claim writes creds to <service>-db in the service namespace" \
  '.[] | select(.kind == "YonPostgres") | .spec.writeConnectionSecretToRef == {"name":"hello-db"}'
check "claim before the Deployment (negative sync wave)" \
  '.[] | select(.kind == "YonPostgres") | .metadata.annotations["argocd.argoproj.io/sync-wave"] == "-1"'
check "sync waves under metadata.annotations" \
  '[.[] | select(.kind == "Namespace" or .kind == "ExternalSecret") | .metadata.annotations["argocd.argoproj.io/sync-wave"]] | all(. != null)'
check "every container exports traces to Tempo over OTLP/HTTP" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].env | any(.name == "OTEL_EXPORTER_OTLP_ENDPOINT" and .value == "http://tempo.tempo.svc:4318")'
check "trace service name is the service name" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].env | any(.name == "OTEL_SERVICE_NAME" and .value == "hello")'

check "no auth: no OIDC_* env" \
  '[.[] | select(.kind == "Deployment") | .spec.template.spec.containers[].env[].name | select(startswith("OIDC_"))] == []'

check "DATABASE_URL built from the PG vars (the common convention)" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].env | any(.name == "DATABASE_URL" and .value == "postgresql://$(PGUSER):$(PGPASSWORD)@$(PGHOST):$(PGPORT)/$(PGDATABASE)")'
check "DATABASE_URL after the vars it expands (k8s only expands earlier ones)" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].env | (map(.name) | index("DATABASE_URL")) > (map(.name) | index("PGPASSWORD"))'
OUT=$(helm template hello "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" \
  --set 'service.deployment.containers.app.env[0].name=DATABASE_URL' \
  --set 'service.deployment.containers.app.env[0].value=postgresql+asyncpg://x')
check "container env overrides a platform var by name, no duplicates" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].env | ([.[] | select(.name == "DATABASE_URL") | .value] == ["postgresql+asyncpg://x"])'
OUT=$(helm template hello "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" \
  --set 'service.deployment.containers.app.env[0].name=EXTRA' \
  --set 'service.deployment.containers.app.env[0].value=$(PGHOST)')
check "container env comes after platform env, so it can use \$(PGHOST)" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].env | (map(.name) | index("EXTRA")) > (map(.name) | index("PGHOST"))'

# Platform-service namespaces sit under the project guard too (yon.dev/guarded
# binding, addons/project-guard.yaml), with no host access unless service.yaml grants it.
check "own namespace is guarded, with no grants by default" \
  '.[] | select(.kind == "Namespace") | .metadata.labels["yon.dev/guarded"] == "true" and .metadata.labels["yon.dev/privileged"] == null and .metadata.annotations["yon.dev/host-paths"] == null and .metadata.annotations["yon.dev/host-ports"] == null'
OUT=$(helm template hello "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" \
  --set service.privileged=true --set 'service.hostPaths={/srv/a,/srv/b}' --set 'service.hostPorts={53}')
check "service.yaml grants land on the namespace the guard reads" \
  '.[] | select(.kind == "Namespace") | .metadata.labels["yon.dev/privileged"] == "true" and .metadata.annotations["yon.dev/host-paths"] == "/srv/a,/srv/b" and .metadata.annotations["yon.dev/host-ports"] == "53"'

# service.group labels everything, pods included, but never the selector (immutable)
OUT=$(helm template hello "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" --set service.group=fetch)
check "service.group labels the pods yon.dev/group" \
  '.[] | select(.kind == "Deployment") | .spec.template.metadata.labels["yon.dev/group"] == "fetch"'
check "service.group stays out of the selector" \
  '.[] | select(.kind == "Deployment") | .spec.selector.matchLabels | has("yon.dev/group") | not'

# Step 3: project service. The project chart owns the namespace; anything
# cluster-scoped or in the shared secrets namespace gets a <project>- prefix so
# two projects can both run a "hello".
OUT=$(helm template hello "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" --set namespace=team-alpha)
check "project service renders no Namespace" \
  'all(.[]; .kind != "Namespace")'
check "namespaced objects land in the project namespace" \
  '[.[] | .metadata.namespace] | all(. == "team-alpha")'
check "database name prefixed with the project (Postgres is shared)" \
  '.[] | select(.kind == "YonPostgres") | .spec.databaseName == "team-alpha-hello"'
check "db claim lives in the project namespace (creds land next to it)" \
  '.[] | select(.kind == "YonPostgres") | .metadata.namespace == "team-alpha"'
check "PGDATABASE is the prefixed database" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].env | any(.name == "PGDATABASE" and .value == "team-alpha-hello")'
check "source secret prefixed in yon-secrets" \
  '.[] | select(.kind == "ExternalSecret") | .spec.data[0].remoteRef.key == "team-alpha-hello-secrets" and .spec.target.name == "hello-secrets"'

# auth: true gets Keycloak OIDC env (full checks in tests/app-oidc.sh)
OUT=$(render auth-app)
check "auth service gets OIDC_ISSUER" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].env | any(.name == "OIDC_ISSUER")'

# Step 2: two containers, path split
OUT=$(render web)
check "web has two containers" \
  '.[] | select(.kind == "Deployment") | [.spec.template.spec.containers[].name] == ["backend","frontend"]'
check "ingress splits by path" \
  '.[] | select(.kind == "Ingress") | [.spec.rules[0].http.paths[] | [.path, .backend.service.port.name]] == [["/","http-frontend"],["/api","http-backend"]]'
check "service targets named container ports" \
  '.[] | select(.kind == "Service") | [.spec.ports[].targetPort] == ["frontend","backend"]'
check "OTel env reaches containers without postgres too" \
  '[.[] | select(.kind == "Deployment") | .spec.template.spec.containers[].env | any(.name == "OTEL_SERVICE_NAME")] | all'
check "explicit probe kept" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].readinessProbe.httpGet.path == "/health"'
check "no postgres: its namespace isn't let through to the shared Postgres" \
  '.[] | select(.kind == "Namespace") | .metadata.labels["yon.dev/postgres"] == null'
check "no postgres, no secrets: no YonPostgres or ExternalSecret" \
  'all(.[]; .kind != "YonPostgres" and .kind != "ExternalSecret")'

# secretsFrom: a service of a project reads a subset of another service's store key
# (one copy of each value), still under the project's prefix the key guard enforces
OUT=$(helm template ingest "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" --set namespace=shop \
  --set 'service.secrets={PLAYER_API_KEY}' --set service.secretsFrom=shop 2>/dev/null || echo '{}')
check "secretsFrom: the service's own ExternalSecret reads the other service's store key" \
  '.[] | select(.kind == "ExternalSecret") | .metadata.name == "hello-secrets" and .spec.target.name == "hello-secrets" and .spec.data == [{"secretKey": "PLAYER_API_KEY", "remoteRef": {"key": "shop-shop-secrets", "property": "PLAYER_API_KEY"}}]'
check "secretsFrom: the pod reads its own Secret" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].envFrom == [{"secretRef": {"name": "hello-secrets"}}]'

# Homelab: host volumes
OUT=$(render stateful)
check "hostPath string defaults to type Directory" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.volumes[] | select(.name == "config") == {"name":"config","hostPath":{"path":"/srv/stateful/config","type":"Directory"}}'
check "explicit hostPath type kept" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.volumes[] | select(.name == "fuse") | .hostPath == {"path":"/dev/fuse","type":"CharDevice"}'
check "other volume sources pass through" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.volumes[] | select(.name == "tmp") == {"name":"tmp","emptyDir":{"medium":"Memory","sizeLimit":"1Gi"}}'
check "volumeMounts untouched" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].volumeMounts == [{"name":"config","mountPath":"/config"}]'
check "hostPath: Recreate, so two pods never write the same dir" \
  '.[] | select(.kind == "Deployment") | .spec.strategy == {"type":"Recreate"}'
OUT=$(helm template hostports charts/yon-service -f "$FIX/hostports/service.yaml" -f "$FIX/hostports/local/values.yaml" 2>/dev/null || echo '[]' )
check "hostNetwork: Recreate (one node: the new pod can't bind ports the old pod holds)" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.hostNetwork == true and .spec.strategy == {"type":"Recreate"}'
OUT=$(render stateful)
check "pod.securityContext lands on the pod spec" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.securityContext == {"runAsUser":1000,"runAsGroup":1000,"runAsNonRoot":true,"supplementalGroups":[44]}'
check "other pod settings pass through" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec | .terminationGracePeriodSeconds == 120 and .shareProcessNamespace == true'
check "pod settings sit beside the chart containers and volumes" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec | (.containers | length) == 1 and (.volumes | length) == 3'
# Native sidecars (restartPolicy: Always) start before the containers and stop
# after them: a log shipper sees the last lines of a draining app.
OUT=$(helm template stateful "$CHART" -f "$FIX/stateful/service.yaml" -f "$FIX/stateful/local/values.yaml" \
  --set-json 'service.deployment.initContainers={"log":{"image":{"ref":"busybox:1"},"restartPolicy":"Always","args":["tail"]}}')
check "initContainers: built like containers, sidecar fields pass through" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.initContainers | length == 1 and .[0].name == "log" and .[0].image == "busybox:1" and .[0].restartPolicy == "Always" and .[0].args == ["tail"]'
check "initContainers: no service ports or default probes" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.initContainers[0] | (has("ports") or has("readinessProbe") or has("livenessProbe")) | not'
OUT=$(render stateful)
check "no initContainers: no initContainers key" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec | has("initContainers") | not'
must_fail "pod.containers" "use deployment.containers" \
  -f "$FIX/stateful/service.yaml" -f "$FIX/stateful/local/values.yaml" --set 'service.pod.containers[0].name=x'
must_fail "pod.volumes" "use service.volumes" \
  -f "$FIX/stateful/service.yaml" -f "$FIX/stateful/local/values.yaml" --set 'service.pod.volumes[0].name=x'
check "tls: false still routes the LAN host" \
  '.[] | select(.kind == "Ingress") | .spec.rules[0].host == "stateful.home"'
check "tls: false drops spec.tls (no https redirect)" \
  '.[] | select(.kind == "Ingress") | .spec | has("tls") | not'
check "tls: false asks cert-manager for no cert" \
  '.[] | select(.kind == "Ingress") | .metadata.annotations["cert-manager.io/cluster-issuer"] == null'
check "no sourceRanges: no allowlist annotation" \
  '.[] | select(.kind == "Ingress") | .metadata.annotations["nginx.ingress.kubernetes.io/whitelist-source-range"] == null'
OUT=$(helm template stateful "$CHART" -f "$FIX/stateful/service.yaml" -f "$FIX/stateful/local/values.yaml" \
  --set 'service.endpoints.internal.sourceRanges={127.0.0.1/32,::1/128}')
check "sourceRanges: ingress-nginx allowlist, comma-joined (the rest get a 403)" \
  '.[] | select(.kind == "Ingress") | .metadata.annotations == {"nginx.ingress.kubernetes.io/whitelist-source-range": "127.0.0.1/32,::1/128"}'
OUT=$(helm template hello "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" \
  --set 'service.endpoints.internal.sourceRanges={10.0.0.0/8}')
check "sourceRanges beside TLS: both annotations" \
  '.[] | select(.kind == "Ingress") | .metadata.annotations == {"cert-manager.io/cluster-issuer": "yon-ca", "nginx.ingress.kubernetes.io/whitelist-source-range": "10.0.0.0/8"}'
# basicAuth: a token-gated API for another platform (ADR 0001: platforms meet at
# public URLs). ingress-nginx checks the htpasswd lines in <name>-basic-auth, which
# an ExternalSecret fills from the service's BASIC_AUTH key in yon-secrets.
OUT=$(helm template hello "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" \
  --set service.endpoints.internal.basicAuth=true)
check "basicAuth: ingress-nginx basic auth against <name>-basic-auth" \
  '.[] | select(.kind == "Ingress") | .metadata.annotations | .["nginx.ingress.kubernetes.io/auth-type"] == "basic" and .["nginx.ingress.kubernetes.io/auth-secret"] == "hello-basic-auth" and (.["nginx.ingress.kubernetes.io/auth-realm"] | length > 0)'
check "basicAuth: ExternalSecret writes the htpasswd as key auth, from the service's BASIC_AUTH" \
  '[.[] | select(.kind == "ExternalSecret" and .metadata.name == "hello-basic-auth")] | length == 1 and .[0].spec.target.name == "hello-basic-auth" and .[0].spec.data == [{"secretKey": "auth", "remoteRef": {"key": "hello-secrets", "property": "BASIC_AUTH"}}]'
check "basicAuth: not injected into the pod's env" \
  '[.[] | select(.kind == "Deployment") | .. | objects | select(has("secretRef")) | .secretRef.name] | all(. != "hello-basic-auth")'
check "no basicAuth: no auth annotations, no basic-auth secret" \
  '([.[] | select(.kind == "ExternalSecret" and .metadata.name == "hello-basic-auth")] | length == 0)' "$(render hello)"
must_fail "basicAuth with tls: false" "basicAuth needs TLS" \
  -f "$FIX/stateful/service.yaml" -f "$FIX/stateful/local/values.yaml" --set service.endpoints.internal.basicAuth=true
# timeoutSeconds: a slow API (an LLM answering for minutes) outlives nginx's 60s default
OUT=$(helm template hello "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" \
  --set service.endpoints.internal.timeoutSeconds=900)
check "timeoutSeconds: read and send timeouts on the Ingress" \
  '.[] | select(.kind == "Ingress") | .metadata.annotations | .["nginx.ingress.kubernetes.io/proxy-read-timeout"] == "900" and .["nginx.ingress.kubernetes.io/proxy-send-timeout"] == "900"'
must_fail "auth with tls: false" "tls: false" \
  -f "$FIX/auth-app/service.yaml" -f "$FIX/auth-app/local/values.yaml" --set service.endpoints.internal.tls=false
OUT=$(render hello)
check "no volumes: no volumes key" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec | has("volumes") | not'
check "no volumes: no strategy key" \
  '.[] | select(.kind == "Deployment") | .spec | has("strategy") | not'
must_fail "replicas 2 with hostPath" "single-writer" \
  -f "$FIX/stateful/service.yaml" -f "$FIX/stateful/local/values.yaml" --set service.deployment.replicas=2
# A project volume (a PVC on a host dir) is single-writer like a hostPath: redis's AOF
must_fail "replicas 2 with a PVC" "single-writer" \
  -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" --set service.volumes.data.persistentVolumeClaim.claimName=data --set service.deployment.replicas=2
OUT=$(helm template x "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" --set service.volumes.data.persistentVolumeClaim.claimName=data 2>/dev/null || echo '{}')
check "PVC: Recreate, so two pods never write the same volume" \
  '.[] | select(.kind == "Deployment") | .spec.strategy == {"type":"Recreate"} and (.spec.template.spec.volumes | any(. == {"name":"data","persistentVolumeClaim":{"claimName":"data"}}))'

# Homelab: scheduled jobs (CronJobs)
OUT=$(render jobs)
check "one CronJob per job, named <service>-<job>" \
  '[.[] | select(.kind == "CronJob") | .metadata.name] | sort == ["jobs-nightly","jobs-sync"]'
check "jobs-only: no Deployment, Service or Ingress" \
  'all(.[]; .kind != "Deployment" and .kind != "Service" and .kind != "Ingress")'
check "schedule, timeZone, suspend from the job" \
  '.[] | select(.metadata.name == "jobs-sync") | .spec | .schedule == "0 3 * * *" and .timeZone == "Europe/London" and .suspend == true'
check "Forbid overlap, 24h starting deadline (catches up a missed night)" \
  '[.[] | select(.kind == "CronJob") | .spec | .concurrencyPolicy == "Forbid" and .startingDeadlineSeconds == 86400] | all'
check "no retries: backoffLimit 0, restartPolicy Never" \
  '[.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec | .backoffLimit == 0 and .template.spec.restartPolicy == "Never"] | all'
check "finished Jobs expire after a day (a kept failed one pins KubeJobFailed)" \
  '[.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.ttlSecondsAfterFinished == 86400] | all'
check "timeoutSeconds is activeDeadlineSeconds, default 3600" \
  '[.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.activeDeadlineSeconds] | sort == [1800,3600]'
check "job pod gets service volumes" \
  '.[] | select(.metadata.name == "jobs-sync") | .spec.jobTemplate.spec.template.spec.volumes == [{"name":"stack","hostPath":{"path":"/srv/stack","type":"Directory"}}]'
check "job pod gets service.pod" \
  '[.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.securityContext == {"runAsUser":1000,"runAsGroup":1000}] | all'
check "job container: image, envFrom secrets, OTel env" \
  '.[] | select(.metadata.name == "jobs-sync") | .spec.jobTemplate.spec.template.spec.containers[0] | .image == "yon-sync:local" and .envFrom == [{"secretRef":{"name":"jobs-secrets"}}] and (.env | any(.name == "OTEL_SERVICE_NAME" and .value == "jobs"))'
check "job pods stay out of the service selector" \
  '[.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.template.metadata.labels["app.kubernetes.io/name"]] | all(. != "jobs")'
must_fail "job without schedule" "schedule is required" \
  -f "$FIX/jobs/service.yaml" -f "$FIX/jobs/local/values.yaml" --set 'service.jobs.sync.schedule=null'
must_fail "jobs-only pod.containers" "use deployment.containers" \
  -f "$FIX/jobs/service.yaml" -f "$FIX/jobs/local/values.yaml" --set 'service.pod.containers[0].name=x'
must_fail "neither containers nor jobs" "deployment.containers, jobs or external" \
  --set service.name=x
OUT=$(helm template jobs "$CHART" -f "$FIX/jobs/service.yaml" -f "$FIX/jobs/local/values.yaml" --set namespace=team-alpha)
check "project CronJobs land in the project namespace" \
  '[.[] | select(.kind == "CronJob") | .metadata.namespace] | all(. == "team-alpha")'
# Beside a Deployment: job containers must not inherit the service ports
OUT=$(helm template hello "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" \
  --set 'service.jobs.ping.schedule=@daily' --set 'service.jobs.ping.containers.curl.image.ref=curl:1')
check "jobs beside containers: Deployment still renders" \
  'any(.[]; .kind == "Deployment")'
check "no ports or probes in job containers" \
  '.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[0] | has("ports") or has("readinessProbe") or has("livenessProbe") | not'
check "job gets the PG env too" \
  '.[] | select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[0].env | any(.name == "PGHOST")'

# Step 3: guard rails
must_fail "duplicate port names across containers" "used by more than one container" \
  -f "$FIX/web/service.yaml" -f "$FIX/web/local/values.yaml" \
  --set 'service.deployment.containers.backend.ports[0].name=frontend'
must_fail "missing image" "image.ref is required" -f "$FIX/hello/service.yaml"
must_fail "multi-port ingress without paths" "needs a path" \
  -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" \
  --set 'service.ports[1].name=metrics' --set 'service.ports[1].port=9090' --set 'service.ports[0].name=http' --set 'service.ports[0].port=8000'

# Step 4: hostPorts get past the project's default-deny (clients arrive un-NATed)
OUT=$(render hello)
check "no host-port policy without a hostPort" 'all(.[]; .kind != "NetworkPolicy")'
check "no PodMonitor or PrometheusRule without metrics" 'all(.[]; .kind != "PodMonitor" and .kind != "PrometheusRule")'
OUT=$(helm template hostport "$CHART" -f "$FIX/hostport/service.yaml" -f "$FIX/hostport/local/values.yaml" --set namespace=team)
check "hostPort opens the container port (9925 -> 9000) to any source, on this service's pods" \
  '.[] | select(.kind == "NetworkPolicy") | .metadata.namespace == "team" and .spec.podSelector.matchLabels == {"app.kubernetes.io/name":"hostport"} and .spec.ingress == [{"ports":[{"port":9000,"protocol":"TCP"}]}]'


# Step 5: service.external puts something outside the cluster (the host's Ollama)
# behind <svc>.<ns>.svc as an ExternalName alias. Not a selector-less Service +
# EndpointSlice: ArgoCD excludes EndpointSlices by default, so one never syncs.
OUT=$(helm template ollama "$CHART" --set namespace=ai --set service.name=ollama --set service.external.host=ollama.home \
  --set-json 'service.ports=[{"name":"http","port":11434}]')
check "external: only a Service, no pods and no EndpointSlice" \
  '[.[].kind] == ["Service"]'
check "external: ExternalName alias to the host name, no selector" \
  '.[0] | .spec.type == "ExternalName" and .spec.externalName == "ollama.home" and (.spec | has("selector") | not)'
must_fail "external without a host" "service.external needs a host" \
  --set namespace=x --set service.name=x --set service.external.foo=1

# Step 6: service.alerts become a PrometheusRule. Alertmanager routes every
# warning/critical to Discord, whatever namespace the rule sits in.
OUT=$(helm template hello "$CHART" -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" --set namespace=team \
  --set-json 'service.alerts=[{"alert":"HelloDown","expr":"up == 0","for":"5m","labels":{"severity":"warning"},"annotations":{"summary":"hello down"}}]')
check "alerts: one PrometheusRule in the service's namespace, no PodMonitor without metrics" \
  '[.[] | select(.kind == "PrometheusRule") | .metadata.namespace] == ["team"] and all(.[]; .kind != "PodMonitor")'
check "alerts: rules passed through as one group named after the service" \
  '.[] | select(.kind == "PrometheusRule") | .spec.groups == [{"name":"hello","rules":[{"alert":"HelloDown","expr":"up == 0","for":"5m","labels":{"severity":"warning"},"annotations":{"summary":"hello down"}}]}]'
check "alerts: the rule carries the service's labels" \
  '.[] | select(.kind == "PrometheusRule") | .metadata.labels["app.kubernetes.io/name"] == "hello"'
must_fail "alert without a severity" "needs labels.severity" \
  -f "$FIX/hello/service.yaml" -f "$FIX/hello/local/values.yaml" \
  --set-json 'service.alerts=[{"alert":"X","expr":"up == 0"}]'

exit $FAILED
