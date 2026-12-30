#!/usr/bin/env bash
set -euo pipefail
# Template assertions for charts/yon-project and the projects ApplicationSets.
# Needs helm and yq (the jq wrapper). Static only: never talks to a cluster.
cd "$(dirname "$0")/.."

CHART=charts/yon-project
FAILED=0

check() { # description jq-expression (must be true over the slurped docs)
  if echo "$OUT" | yq -s -e "$2" >/dev/null 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"; FAILED=1
  fi
}

helm lint "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml >/dev/null && echo "ok   helm lint" || { echo "FAIL helm lint"; FAILED=1; }
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml 2>/dev/null || true)

# Step 1: namespace + RBAC
check "project namespace labelled as a project" \
  '.[] | select(.kind == "Namespace") | .metadata.name == "team-alpha" and .metadata.labels["yon.dev/project"] == "team-alpha"'
check "namespace syncs before everything else" \
  '.[] | select(.kind == "Namespace") | .metadata.annotations["argocd.argoproj.io/sync-wave"] == "-1"'
check "namespace labelled managed-by yon" \
  '.[] | select(.kind == "Namespace") | .metadata.labels["app.kubernetes.io/managed-by"] == "yon"'
check "deployer ServiceAccount in the project namespace" \
  '.[] | select(.kind == "ServiceAccount") | .metadata.name == "team-alpha-deployer" and .metadata.namespace == "team-alpha"'
check "members get yon-member and view, by RoleBinding in the project namespace only" \
  '[.[] | select(.kind == "RoleBinding") | [.metadata.namespace, .roleRef.kind, .roleRef.name]] | sort == [["team-alpha","ClusterRole","view"],["team-alpha","Role","yon-member"]]'
check "both bindings: the deployer and the project's Keycloak group" \
  '[.[] | select(.kind == "RoleBinding") | .subjects] | all(. == [{"kind":"ServiceAccount","name":"team-alpha-deployer","namespace":"team-alpha"},{"kind":"Group","name":"oidc:team-alpha","apiGroup":"rbac.authorization.k8s.io"}])'
# An allowlist: Ingress would let a member take another app's hostname, NetworkPolicy
# lift the isolation, serviceaccounts/token and roles widen their own access
check "yon-member writes workloads and their config, nothing else" \
  '[.[] | select(.kind == "Role") | .rules[].resources[]] | sort == ["configmaps","cronjobs","daemonsets","deployments","deployments/scale","horizontalpodautoscalers","jobs","persistentvolumeclaims","pods","pods/attach","pods/eviction","pods/exec","pods/portforward","replicasets","replicasets/scale","statefulsets","statefulsets/scale"]'
check "yon-member has no wildcard" \
  '[.[] | select(.kind == "Role") | .rules[] | (.apiGroups + .resources + .verbs)[]] | index("*") == null'
check "nothing cluster-scoped besides the namespace" \
  'all(.[]; .kind == "Namespace" or .metadata.namespace == "team-alpha")'

check "no ArgoCD AppProject unless asked (Kind's test projects stay in default)" \
  'all(.[]; .kind != "AppProject")'
# k3s projects: one ArgoCD project each, so the UI groups apps by project
# and a project can only deploy into its own namespace.
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml --set argoProject=true 2>/dev/null || true)
check "argoProject renders an AppProject named after the project, in argocd" \
  '[.[] | select(.kind == "AppProject")] | length == 1 and .[0].metadata.name == "team-alpha" and .[0].metadata.namespace == "argocd"'
check "the project deploys only into the project namespace on this cluster" \
  '.[] | select(.kind == "AppProject") | .spec.destinations == [{"server":"https://kubernetes.default.svc","namespace":"team-alpha"}]'
check "the project allows no cluster-scoped resources" \
  '.[] | select(.kind == "AppProject") | (.spec.clusterResourceWhitelist // []) == []'
check "the project only takes sources from the YON repo" \
  '.[] | select(.kind == "AppProject") | .spec.sourceRepos == ["https://github.com/Jabril-Mahamud/yon.git"]'
# Platform roles: the platform's Keycloak groups get admin / member / viewer on
# its apps (ArgoCD) and its namespaces (k8s); nobody else sees them (policy.default "").
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml --set argoProject=true --set platform=acme 2>/dev/null || true)
check "AppProject roles: acme-admin all, acme-member get/sync/action/logs, acme-viewer get, all on team-alpha/* only" \
  '.[] | select(.kind == "AppProject") | [.spec.roles[] | {name, groups, policies}] == [
    {"name":"admin","groups":["acme-admin"],"policies":["p, proj:team-alpha:admin, applications, *, team-alpha/*, allow","p, proj:team-alpha:admin, logs, get, team-alpha/*, allow"]},
    {"name":"member","groups":["acme-member"],"policies":["p, proj:team-alpha:member, applications, get, team-alpha/*, allow","p, proj:team-alpha:member, applications, sync, team-alpha/*, allow","p, proj:team-alpha:member, applications, action/*, team-alpha/*, allow","p, proj:team-alpha:member, logs, get, team-alpha/*, allow"]},
    {"name":"viewer","groups":["acme-viewer"],"policies":["p, proj:team-alpha:viewer, applications, get, team-alpha/*, allow"]}]'
check "platform groups: admin and viewer get the built-in roles, member gets yon-member and view" \
  '([.[] | select(.kind == "RoleBinding") | .roleRef.name as $r | .subjects[] | select(.name | startswith("oidc:acme-")) | [.name, $r]] | sort == [["oidc:acme-admin","admin"],["oidc:acme-member","view"],["oidc:acme-member","yon-member"],["oidc:acme-viewer","view"]]) and all(.[] | select(.kind == "RoleBinding"); .metadata.namespace == "team-alpha")'
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml 2>/dev/null || true)
check "no platform, no platform bindings (Kind's sandbox keeps its per-project group)" \
  '[.[] | select(.kind == "RoleBinding" and (.metadata.name | startswith("platform-")))] == []'
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml 2>/dev/null || true)

# Step 2: quotas
check "ResourceQuota caps requests, memory limits and object counts" \
  '.[] | select(.kind == "ResourceQuota") | .spec.hard | has("requests.cpu") and has("requests.memory") and has("limits.memory") and has("pods")'
check "no LoadBalancer or NodePort services (Kind has no LB; ingress is the way in)" \
  '.[] | select(.kind == "ResourceQuota") | .spec.hard["services.loadbalancers"] == "0" and .spec.hard["services.nodeports"] == "0"'
check "LimitRange defaults every container (quota rejects pods without them)" \
  '.[] | select(.kind == "LimitRange") | .spec.limits[0] | .type == "Container" and .defaultRequest.cpu and .defaultRequest.memory and .default.memory'
check "no CPU limit default (throttling, not protection)" \
  '.[] | select(.kind == "LimitRange") | .spec.limits[0].default | has("cpu") | not'

# Step 3: network policies
NP='.[] | select(.kind == "NetworkPolicy")'
check "default-deny ingress for every pod" \
  "[$NP | select(.spec.podSelector == {} and .spec.policyTypes == [\"Ingress\"] and (.spec.ingress // []) == [])] | length == 1"
check "pods in the project namespace reach each other" \
  "[$NP | .spec.ingress[]?.from[]? | select(.podSelector == {} and (has(\"namespaceSelector\") | not))] | length == 1"
for ns in ingress-nginx monitoring; do
  check "ingress allowed from $ns" \
    "[$NP | .spec.ingress[]?.from[]?.namespaceSelector.matchLabels[\"kubernetes.io/metadata.name\"]] | any(. == \"$ns\")"
done
check "egress left open (DB, Tempo, DNS live outside the namespace)" \
  "[$NP | .spec.policyTypes[]] | all(. == \"Ingress\")"

# Step 4: host access, read by addons/project-guard.yaml off the namespace
check "defaults grant no host access (no privileged label, no host annotations)" \
  '.[] | select(.kind == "Namespace") | (.metadata.labels | has("yon.dev/privileged") | not) and (.metadata.annotations | has("yon.dev/host-paths") or has("yon.dev/host-ports") | not)'
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml \
  --set 'project.privileged=true,project.hostPaths={/srv/media,/dev/fuse},project.hostPorts={8096,5000}' 2>/dev/null || true)
check "privileged project labelled yon.dev/privileged=true" \
  '.[] | select(.kind == "Namespace") | .metadata.labels["yon.dev/privileged"] == "true"'
check "host paths annotated comma-joined" \
  '.[] | select(.kind == "Namespace") | .metadata.annotations["yon.dev/host-paths"] == "/srv/media,/dev/fuse"'
check "host ports annotated comma-joined" \
  '.[] | select(.kind == "Namespace") | .metadata.annotations["yon.dev/host-ports"] == "8096,5000"'
check "host access stays on the namespace (nothing else cluster-scoped)" \
  'all(.[]; .kind == "Namespace" or .metadata.namespace == "team-alpha")'

# Hostnames beyond its own, read by addons/host-guard.yaml
OUT=$(helm template shop "$CHART" --set 'project.name=shop,project.hosts={shop.example.com,*}' 2>/dev/null || true)
check "extra hosts annotated comma-joined" \
  '.[] | select(.kind == "Namespace") | .metadata.annotations["yon.dev/hosts"] == "shop.example.com,*"'
OUT=$(helm template shop "$CHART" --set project.name=shop 2>/dev/null || true)
check "no extra hosts by default" \
  '.[] | select(.kind == "Namespace") | .metadata.annotations | has("yon.dev/hosts") | not'

OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml \
  --set 'project.privileged={fetch,player}' 2>/dev/null || true)
check "privileged as a list: annotated privileged-for, no project-wide label" \
  '.[] | select(.kind == "Namespace") | .metadata.annotations["yon.dev/privileged-for"] == "fetch,player" and .metadata.labels["yon.dev/privileged"] == null'

OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml --set project.quota.pods=3 2>/dev/null || true)
check "project.yaml overrides a single quota key, keeps the rest" \
  '.[] | select(.kind == "ResourceQuota") | .spec.hard.pods == "3" and .spec.hard["requests.cpu"] != null'

# yon.dev/platform groups the namespace in the UI (internal.scope); the
# ApplicationSets pass it from the path. On the Namespace only, and only when set
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml --set platform=sandbox 2>/dev/null || true)
check "namespace labelled with its platform" \
  '.[] | select(.kind == "Namespace") | .metadata.labels["yon.dev/platform"] == "sandbox"'
check "platform label on the Namespace only" \
  '[.[] | select(.kind != "Namespace") | .metadata.labels["yon.dev/platform"] // empty] == []'
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml 2>/dev/null || true)
check "no platform value, no label" \
  '.[] | select(.kind == "Namespace") | .metadata.labels | has("yon.dev/platform") | not'

# The ApplicationSet that renders platforms/sandbox/projects/* (Kind)
OUT=$(cat addons/projects.yaml 2>/dev/null || true)
check "projects ApplicationSet over platforms/sandbox/projects/* on main" \
  '.[0] | .kind == "ApplicationSet" and .spec.generators[0].git.directories[0].path == "platforms/sandbox/projects/*" and .spec.generators[0].git.revision == "main"'
check "app named project-<name>, rendering charts/yon-project" \
  '.[0] | .spec.template.metadata.name == "project-{{.path.basename}}" and .spec.template.spec.source.path == "charts/yon-project"'
check "values from platforms/sandbox/projects/<name>/project.yaml" \
  '.[0] | .spec.template.spec.source.helm.valueFiles == ["../../platforms/sandbox/projects/{{.path.basename}}/project.yaml"]'
check "auto-sync with prune and self-heal" \
  '.[0] | .spec.template.spec.syncPolicy.automated.prune and .spec.template.spec.syncPolicy.automated.selfHeal'
check "Kind projects labelled platform sandbox" \
  '.[0] | .spec.template.spec.source.helm.parameters | any(.name == "platform" and .value == "sandbox")'

# Services inside projects: platforms/sandbox/projects/<project>/services/<svc>/
OUT=$(cat addons/project-services.yaml 2>/dev/null || true)
check "project-services ApplicationSet over platforms/sandbox/projects/*/services/* on main" \
  '.[0] | .kind == "ApplicationSet" and .spec.generators[0].git.directories[0].path == "platforms/sandbox/projects/*/services/*" and .spec.generators[0].git.revision == "main"'
check "syncs after the projects themselves (wave 8)" \
  '.[0] | .metadata.annotations["argocd.argoproj.io/sync-wave"] == "8"'
check "app named <project>-<service> (app names are global)" \
  '.[0] | .spec.template.metadata.name == "{{index .path.segments 3}}-{{.path.basename}}"'
check "renders charts/yon-service into the project namespace" \
  '.[0] | .spec.template.spec.source.path == "charts/yon-service" and .spec.template.spec.destination.namespace == "{{index .path.segments 3}}"'
check "chart told the project namespace" \
  '.[0] | .spec.template.spec.source.helm.parameters == [{"name":"namespace","value":"{{index .path.segments 3}}"}]'
check "values: service.yaml then local/values.yaml" \
  '.[0] | .spec.template.spec.source.helm.valueFiles == ["../../{{.path.path}}/service.yaml", "../../{{.path.path}}/local/values.yaml"]'

# Problem: notch.dev/* labels outlived the rename (ADR 0002 tier 3).
# Fix: projects carry yon.dev/* only.
# Context: the guard and the UI read yon.dev; a stale notch.dev key would look like a grant that does nothing.
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml 2>/dev/null || true)
check "no notch.dev keys on any project object" '[.[] | (.metadata.labels // {}), (.metadata.annotations // {}) | keys[]] | all(startswith("notch.dev") | not)'

# restrictEgress: off by default; on, a project reaches YON's own services, the
# front door and public addresses only (a platform is one business)
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml 2>/dev/null || true)
check "egress open by default (no restrict-egress)" \
  '[.[] | select(.metadata.name == "restrict-egress")] == []'
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml \
  --set project.restrictEgress=true --set 'frontDoor={10.88.0.1/32,10.42.0.1/32}' 2>/dev/null || true)
EG='.[] | select(.kind == "NetworkPolicy" and .metadata.name == "restrict-egress") | .spec'
check "restrict-egress: every pod, egress only" \
  "$EG | .podSelector == {} and .policyTypes == [\"Egress\"]"
check "restrict-egress: own namespace, kube-dns 53, platform-db 5432, Tempo OTLP" \
  "$EG | .egress as \$e | (\$e | any(.to == [{\"podSelector\": {}}])) and (\$e | any(.to[0].podSelector.matchLabels[\"k8s-app\"] == \"kube-dns\" and .to[0].namespaceSelector.matchLabels[\"kubernetes.io/metadata.name\"] == \"kube-system\" and ([.ports[].port] | unique == [53]))) and (\$e | any(.to[0].namespaceSelector.matchLabels[\"kubernetes.io/metadata.name\"] == \"platform-db\" and .ports == [{\"port\": 5432, \"protocol\": \"TCP\"}])) and (\$e | any(.to[0].namespaceSelector.matchLabels[\"kubernetes.io/metadata.name\"] == \"tempo\" and ([.ports[].port] == [4317, 4318])))"
check "restrict-egress: the front door on 80/443/8443 only" \
  "$EG | .egress | any([.to[].ipBlock.cidr] == [\"10.88.0.1/32\", \"10.42.0.1/32\"] and ([.ports[].port] == [80, 443, 8443]))"
check "restrict-egress: the internet minus pods, Services, node, LAN and tailnet" \
  "$EG | .egress | any(.to == [{\"ipBlock\": {\"cidr\": \"0.0.0.0/0\", \"except\": [\"10.0.0.0/8\", \"172.16.0.0/12\", \"192.168.0.0/16\", \"100.64.0.0/10\", \"169.254.0.0/16\"]}}] and (has(\"ports\") | not))"
check "restrict-egress: no rule reaches another project's pods" \
  "[$EG | .egress[].to[] | select(has(\"namespaceSelector\")) | .namespaceSelector.matchLabels[\"kubernetes.io/metadata.name\"]] | all(. == \"kube-system\" or . == \"platform-db\" or . == \"tempo\")"
check "restrict-egress: no host port rule unless the project lists hostEgressPorts" \
  "[$EG | .egress[] | select(any(.to[]; .ipBlock.cidr == \"10.88.0.1/32\")) | [.ports[].port]] == [[80, 443, 8443]]"
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml \
  --set project.restrictEgress=true --set 'frontDoor={10.88.0.1/32,10.42.0.1/32}' --set 'project.hostEgressPorts={8096,6443}' 2>/dev/null || true)
check "restrict-egress: hostEgressPorts opens the front door's addresses on those ports only" \
  "[$EG | .egress[] | select(any(.to[]; .ipBlock.cidr == \"10.88.0.1/32\")) | {to: [.to[].ipBlock.cidr], ports: [.ports[].port]}] == [{\"to\": [\"10.88.0.1/32\", \"10.42.0.1/32\"], \"ports\": [80, 443, 8443]}, {\"to\": [\"10.88.0.1/32\", \"10.42.0.1/32\"], \"ports\": [8096, 6443]}]"

# Volumes: a static PV per entry, pre-bound by claimRef to the project's PVC of the
# same name, on the host dir git names. Tenants can't make PVs (cluster-scoped), so
# git grants the dir, not the guard; Retain + Prune=false: nothing deletes the data.
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml \
  --set project.volumes.clips.path=/srv/x --set project.volumes.clips.size=50Gi 2>/dev/null || echo '{}')
check "volume: a Retain hostPath PV on the named dir, bound to the project's claim only" \
  '.[] | select(.kind == "PersistentVolume") | .metadata.name == "team-alpha-clips" and .spec.persistentVolumeReclaimPolicy == "Retain" and .spec.hostPath == {"path": "/srv/x", "type": "Directory"} and .spec.claimRef == {"namespace": "team-alpha", "name": "clips"} and .spec.storageClassName == "" and .spec.capacity.storage == "50Gi" and .spec.accessModes == ["ReadWriteOnce"]'
check "volume: the PVC names its PV and no class (local-path never takes it)" \
  '.[] | select(.kind == "PersistentVolumeClaim") | .metadata.namespace == "team-alpha" and .metadata.name == "clips" and .spec.volumeName == "team-alpha-clips" and .spec.storageClassName == "" and .spec.resources.requests.storage == "50Gi"'
check "volume: ArgoCD never prunes or deletes the PV or PVC" \
  '[.[] | select(.kind | IN("PersistentVolume", "PersistentVolumeClaim")) | .metadata.annotations["argocd.argoproj.io/sync-options"]] | length == 2 and all(. == "Prune=false,Delete=false")'
check "only the PV is cluster-scoped beside the namespace" \
  'all(.[]; .kind == "Namespace" or .kind == "PersistentVolume" or .metadata.namespace == "team-alpha")'
OUT=$(helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml --set project.volumes.uploads.size=2Gi 2>/dev/null || echo '{}')
check "volume without a path: a PVC on the default storage class, no PV" \
  '([.[] | select(.kind == "PersistentVolume")] == []) and (.[] | select(.kind == "PersistentVolumeClaim") | .metadata.name == "uploads" and .metadata.labels["yon.dev/project"] == "team-alpha" and (.spec | has("storageClassName") or has("volumeName") | not) and .spec.resources.requests.storage == "2Gi")'
for bad in relative/dir /mnt/../etc; do
  if helm template team-alpha "$CHART" -f platforms/sandbox/projects/team-alpha/project.yaml --set "project.volumes.v.path=$bad" >/dev/null 2>&1; then
    echo "FAIL volume path $bad is refused"; FAILED=1
  else echo "ok   volume path $bad is refused"; fi
done

exit $FAILED
