{{- define "yon.name" -}}
{{- required "service.name is required" .Values.service.name -}}
{{- end }}

{{/* No app.kubernetes.io/instance: ArgoCD overwrites it and selectors are immutable */}}
{{- define "yon.selector" -}}
app.kubernetes.io/name: {{ include "yon.name" . }}
{{- end }}

{{/* yon.dev/group: what the service does inside its project (the UI's sections, the
guard's privileged list). Never in yon.selector: selectors are immutable */}}
{{- define "yon.labels" -}}
{{ include "yon.selector" . }}
app.kubernetes.io/managed-by: yon
{{- with .Values.service.group }}
yon.dev/group: {{ . | quote }}
{{- end }}
{{- end }}

{{/* Project services set .Values.namespace; platform services get their own */}}
{{- define "yon.namespace" -}}
{{- .Values.namespace | default (include "yon.name" .) -}}
{{- end }}

{{/* Names that must be unique outside the namespace: Database and Role are
cluster-scoped, source secrets share yon-secrets. Project-prefixed so two
projects can both run a "web" */}}
{{- define "yon.id" -}}
{{- if .Values.namespace }}{{ .Values.namespace }}-{{ end }}{{ include "yon.name" . }}
{{- end }}

{{/* service.volumes is a map (Helm replaces lists on merge). `hostPath: <path>`
is shorthand; type defaults to Directory so a wrong path fails the pod instead
of kubelet creating an empty dir. Any other source passes through as-is */}}
{{- define "yon.volumes" -}}
{{- $out := list }}
{{- range $name, $v := .Values.service.volumes }}
{{- $v = deepCopy $v }}
{{- if kindIs "string" $v.hostPath }}
{{- $_ := set $v "hostPath" (dict "path" $v.hostPath "type" ($v.type | default "Directory")) }}
{{- $_ := unset $v "type" }}
{{- end }}
{{- $out = append $out (merge (dict "name" $name) $v) }}
{{- end }}
{{- toYaml $out }}
{{- end }}

{{/* service.pod, shared by the Deployment and CronJob pod specs. The chart
builds containers and volumes (env, probes, hostPath defaults); a raw copy
would silently replace them */}}
{{- define "yon.pod" -}}
{{- $pod := deepCopy (.Values.service.pod | default dict) }}
{{- if hasKey $pod "containers" }}{{ fail "service.pod can't set containers: use deployment.containers or jobs" }}{{ end }}
{{- if hasKey $pod "volumes" }}{{ fail "service.pod can't set volumes: use service.volumes" }}{{ end }}
{{- if and (eq .Values.podSecurity "restricted") .Values.service.rootImage }}
{{- /* Root in the container is an ordinary user on the server */}}
{{- $_ := set $pod "hostUsers" false }}
{{- $_ := set $pod "securityContext" (merge ($pod.securityContext | default dict) (dict "seccompProfile" (dict "type" "RuntimeDefault"))) }}
{{- else if eq .Values.podSecurity "restricted" }}
{{- /* A numeric user, so runAsNonRoot passes on images with no USER (Railpack's) or a named one; the service's own wins */}}
{{- $_ := set $pod "securityContext" (merge ($pod.securityContext | default dict) (dict "runAsNonRoot" true "runAsUser" 65532 "runAsGroup" 65532 "fsGroup" 65532 "seccompProfile" (dict "type" "RuntimeDefault"))) }}
{{- end }}
{{- with $pod }}
{{- toYaml . }}
{{- end }}
{{- end }}

{{/* Container map -> container list, shared by the Deployment and CronJobs.
Args: root (chart context), containers (the map), path (for error messages),
inheritPorts: containers without ports take the service ports, and anything
with ports gets default tcp probes. Jobs pass false: a probe would kill a
batch run, and nothing routes to it */}}
{{- define "yon.containers" -}}
{{- $root := .root }}
{{- $svc := $root.Values.service }}
{{- $name := include "yon.name" $root }}
{{- $seen := dict }}
{{- $containers := list }}
{{- range $cname, $c := .containers }}
{{- $c = $c | default dict }}
{{- $raw := $c.ports }}
{{- if and (not $raw) $.inheritPorts }}
{{- $raw = list }}
{{- range $svc.ports }}{{ $raw = append $raw (dict "name" .name "containerPort" .port) }}{{ end }}
{{- end }}
{{- $ports := list }}
{{- range $raw }}
{{- /* Port names are pod-wide: two containers both naming a port "http" collide */}}
{{- if hasKey $seen .name }}{{ fail (printf "port name %q is used by more than one container" .name) }}{{ end }}
{{- $_ := set $seen .name true }}
{{- $ports = append $ports (merge (deepCopy .) (dict "protocol" "TCP")) }}
{{- end }}
{{- $out := omit $c "image" "ports" }}
{{- $_ := set $out "name" $cname }}
{{- $_ := set $out "image" (required (printf "%s.%s.image.ref is required" $.path $cname) (dig "image" "ref" "" $c)) }}
{{- with $ports }}
{{- $_ := set $out "ports" . }}
{{- if $.inheritPorts }}
{{- $probe := dict "tcpSocket" (dict "port" (first .).name) }}
{{- if not $c.readinessProbe }}{{ $_ := set $out "readinessProbe" $probe }}{{ end }}
{{- if not $c.livenessProbe }}{{ $_ := set $out "livenessProbe" $probe }}{{ end }}
{{- /* Holds off liveness for up to 300s; a slow start no longer crash-loops.
     Uses the container's own liveness check if it has one: loopback-only
     containers override it because the tcp default dials the pod IP */}}
{{- if not $c.startupProbe }}{{ $_ := set $out "startupProbe" (merge (dict "periodSeconds" 10 "failureThreshold" 30) (deepCopy ($c.livenessProbe | default $probe))) }}{{ end }}
{{- end }}
{{- end }}
{{- if $svc.secrets }}
{{- $_ := set $out "envFrom" (append ($c.envFrom | default list) (dict "secretRef" (dict "name" (printf "%s-secrets" $name)))) }}
{{- end }}
{{- /* Platform env first, container env last: k8s only expands $(VAR) from earlier entries, so apps can build on $(PGHOST) etc. */}}
{{- $platform := list }}
{{- if $svc.postgres }}
{{- /* provider-sql writes endpoint, not host */}}
{{- range $k, $key := dict "PGHOST" "endpoint" "PGPORT" "port" "PGUSER" "username" "PGPASSWORD" "password" }}
{{- $platform = append $platform (dict "name" $k "valueFrom" (dict "secretKeyRef" (dict "name" (printf "%s-db" $name) "key" $key))) }}
{{- end }}
{{- $platform = append $platform (dict "name" "PGDATABASE" "value" (include "yon.id" $root)) }}
{{- /* The Heroku/Railway convention most apps read. provider-sql passwords are alphanumeric, so no URL-encoding */}}
{{- $platform = append $platform (dict "name" "DATABASE_URL" "value" "postgresql://$(PGUSER):$(PGPASSWORD)@$(PGHOST):$(PGPORT)/$(PGDATABASE)") }}
{{- end }}
{{- /* Standard OTel SDK vars: apps that don't trace ignore them. Tempo only takes traces, so metrics/logs exporters are off */}}
{{- range $k, $v := dict "OTEL_EXPORTER_OTLP_ENDPOINT" $root.Values.otlpEndpoint "OTEL_EXPORTER_OTLP_PROTOCOL" "http/protobuf" "OTEL_SERVICE_NAME" $name "OTEL_METRICS_EXPORTER" "none" "OTEL_LOGS_EXPORTER" "none" }}
{{- $platform = append $platform (dict "name" $k "value" $v) }}
{{- end }}
{{- if $svc.auth }}
{{- /* The secret has no other route in: scripts/app-clients.sh writes it to yon-secrets, ESO syncs it */}}
{{- if not (has "OIDC_CLIENT_SECRET" ($svc.secrets | default list)) }}{{ fail "auth needs OIDC_CLIENT_SECRET in secrets" }}{{ end }}
{{- /* Realm clients are global, so project services get the project-prefixed id */}}
{{- $platform = concat $platform (list (dict "name" "OIDC_ISSUER" "value" $root.Values.oidcIssuer) (dict "name" "OIDC_CLIENT_ID" "value" (include "yon.id" $root))) }}
{{- $platform = append $platform (dict "name" "OIDC_CLIENT_SECRET" "valueFrom" (dict "secretKeyRef" (dict "name" (printf "%s-secrets" $name) "key" "OIDC_CLIENT_SECRET"))) }}
{{- end }}
{{- /* A container var replaces the platform one of the same name; duplicates break server-side apply */}}
{{- $own := dict }}
{{- range $c.env }}{{ $_ := set $own .name true }}{{ end }}
{{- $env := list }}
{{- range $platform }}{{ if not (hasKey $own .name) }}{{ $env = append $env . }}{{ end }}{{ end }}
{{- $_ := set $out "env" (concat $env ($c.env | default list)) }}
{{- if and (eq $root.Values.podSecurity "restricted") $svc.rootImage }}
{{- $_ := set $out "securityContext" (merge (deepCopy ($c.securityContext | default dict)) (dict "allowPrivilegeEscalation" false)) }}
{{- else if eq $root.Values.podSecurity "restricted" }}
{{- /* Every container, init and sidecar too, as Pod Security restricted asks; the container's own settings win.
     shortcut: no readOnlyRootFilesystem, Next.js (the fastapi-nextjs starter) and Railpack apps write under /app; add it once services declare their writable dirs */}}
{{- $_ := set $out "securityContext" (merge (deepCopy ($c.securityContext | default dict)) (dict "runAsNonRoot" true "allowPrivilegeEscalation" false "capabilities" (dict "drop" (list "ALL")) "seccompProfile" (dict "type" "RuntimeDefault"))) }}
{{- end }}
{{- $containers = append $containers $out }}
{{- end }}
{{- toYaml $containers }}
{{- end }}
