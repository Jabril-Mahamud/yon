#!/usr/bin/env bash
set -euo pipefail
# Static checks for the cloud target: clusters/cloud.yaml roots the shared
# addons (minus what names Kind's hosts) plus clusters/cloud/addons, rendered
# here as ArgoCD would with a made-up domain and platform. Needs yq (the jq
# wrapper) and jsonnet (mise.toml). Never talks to a cluster.
cd "$(dirname "$0")/.."

FAILED=0
OUT=''
check() { # description jq-expr [json]
  if echo "${3:-$OUT}" | yq -e "$2" >/dev/null 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"; FAILED=1
  fi
}

# Root apps: the shared root's settings, its own excludes, and an overlay that
# gets the domain and platform only as extVars kind-up fills in.
CLOUD=$(yq -s . clusters/cloud.yaml)
ROOT=$(echo "$CLOUD" | yq '.[] | select(.metadata.name == "root")')
OVERLAY=$(echo "$CLOUD" | yq '.[] | select(.metadata.name == "root-cloud")')
check "cloud.yaml holds the two root Applications" 'length == 2 and all(.kind == "Application")' "$CLOUD"
check "root: addons, recursive, same syncPolicy as Kind's" \
  ". as \$r | $(yq -c . clusters/kind.yaml) as \$k | \$r.spec.source.path == \"addons\" and \$r.spec.source.directory.recurse and \$r.spec.syncPolicy == \$k.spec.syncPolicy" "$ROOT"
for f in ingress-nginx.yaml services.yaml projects.yaml project-services.yaml kube-prometheus-stack.yaml keycloak/ingress.yaml keycloak/realm.yaml yon-system/yon-ui.yaml 'yon-system/yon-ui/*'; do
  re=$(sed 's/[.*]/\\\\&/g' <<<"$f")
  check "root excludes $f (Kind's hosts or platform)" \
    ".spec.source.directory.exclude | test(\"(^|[{,])${re}([},]|\$)\")" "$ROOT"
done
check "overlay: clusters/cloud/addons, recursive, settings as kind-up's placeholders" \
  '.spec.source.path == "clusters/cloud/addons" and .spec.source.directory.recurse and ([.spec.source.directory.jsonnet.extVars[] | {(.name): .value}] | add) == {"domain": "@YON_DOMAIN@", "platform": "@YON_PLATFORM@", "acmeEmail": "@YON_ACME_EMAIL@", "acmeIssuer": "@YON_ACME_ISSUER@"}' "$OVERLAY"

# Nothing of the homelab: no k3s overlay file, platform, LAN name or host path.
if grep -rnE 'clusters/k3s|\.home\b|/mnt/hdd|10\.88\.|platforms/[a-z]' clusters/cloud.yaml clusters/cloud | grep -v '^[^:]*:[0-9]*: *\(#\|//\)'; then
  echo "FAIL cloud files reference the homelab"; FAILED=1
else
  echo "ok   cloud files reference no homelab file, platform or host"
fi
# The shared addons the cloud root still syncs read no homelab platform either
SHARED=$(find addons -name '*.yaml' | grep -vE '^addons/(ingress-nginx|services|projects|project-services|kube-prometheus-stack)\.yaml$|^addons/keycloak/(ingress|realm)\.yaml$|^addons/yon-system/yon-ui(\.yaml|/)')
if grep -nE 'platforms/[a-z]|clusters/k3s' $SHARED | grep -v ':[0-9]*: *#'; then
  echo "FAIL a shared addon the cloud syncs reads a homelab or Kind platform"; FAILED=1
else
  echo "ok   shared addons on the cloud read no homelab or Kind platform"
fi

# The overlay as ArgoCD renders it: .jsonnet with the extVars, plus plain YAML
RENDER='[]'
for f in $(find clusters/cloud/addons -name '*.jsonnet' -o -name '*.yaml' | sort); do
  case $f in
    *.jsonnet) doc=$(jsonnet -V domain=acme.example -V platform=acme -V acmeEmail=ops@acme.example -V acmeIssuer=letsencrypt-staging "$f") || { echo "FAIL $f renders"; FAILED=1; continue; } ;;
    *) doc=$(yq -s . "$f") ;;
  esac
  RENDER=$(jq -c --argjson d "$doc" '. + (if ($d | type) == "array" then $d else [$d] end)' <<<"$RENDER")
done
OUT=$RENDER
check "overlay renders" 'length > 0'
check "no Kind host, :8080 or sandbox left in the overlay" '[.. | strings | select(test("yon\\.localhost|:8080|sandbox"))] | length == 0'
check "hosts are on the domain" \
  '[.[] | select(.metadata.name == "kube-prometheus-stack") | .spec.source.helm.valuesObject.grafana.ingress.hosts[]] == ["grafana.acme.example"]'
check "keycloak Ingress on the domain" \
  '.[] | select(.kind == "Ingress" and .metadata.name == "keycloak") | .spec.rules[0].host == "keycloak.acme.example"'
check "yon-ui on the domain, trusting the cloud's Keycloak" \
  '.[] | select(.metadata.name == "yon-ui") | .spec.sources[0].helm | .valuesObject.service.endpoints.internal.hosts == ["yon.acme.example"] and (.parameters | index({"name": "oidcIssuer", "value": "https://keycloak.acme.example/realms/yon"}))'
# Keycloak's admin console off the internet: tailnet and loopback only
KC='.[] | select(.kind == "Ingress" and .metadata.namespace == "keycloak")'
check "keycloak: the public Ingress serves only the yon realm and /resources, no allowlist" \
  "$KC | select(.metadata.name == \"keycloak\") | [.spec.rules[].http.paths[].path] == [\"/realms/yon\", \"/resources\"] and (.metadata.annotations | has(\"nginx.ingress.kubernetes.io/whitelist-source-range\") | not)"
check "keycloak: /admin and /realms/master allowlisted to the tailnet (v4 and v6) and loopback" \
  "$KC | select(.metadata.name == \"keycloak-admin\") | [.spec.rules[].http.paths[].path] == [\"/admin\", \"/realms/master\"] and .metadata.annotations[\"nginx.ingress.kubernetes.io/whitelist-source-range\"] == \"100.64.0.0/10,fd7a:115c:a1e0::/48,127.0.0.1/32,::1/128\" and (.metadata.annotations | has(\"cert-manager.io/cluster-issuer\") | not)"
check "keycloak: no other path on its host" "[$KC | .spec.rules[].http.paths[].path] | length == 4"
check "ingress-nginx: client IPs reach the allowlist (host network, no forwarded headers or PROXY protocol)" \
  '.[] | select(.metadata.name == "ingress-nginx") | .spec.source.helm.valuesObject.controller | .hostNetwork == true and ((.config // {}) | (."use-forwarded-headers" // "false") == "false" and (."use-proxy-protocol" // "false") == "false")'
UI_REF=localhost:5001/yon-ui:$(sed -n "s/^local tag = '\(.*\)';/\1/p" clusters/cloud/addons/yon-ui.jsonnet)
check "yon-ui: deploy Jobs get YON_TARGET=cloud, the domain and the platform" \
  '.[] | select(.metadata.name == "yon-ui") | .spec.sources[0].helm.valuesObject.service.deployment.containers.api.env | from_entries | .YON_TARGET == "cloud" and .YON_DOMAIN == "acme.example" and .YON_PLATFORM == "acme"'
# yon add fails on cloud without YON_DOMAIN: Server.jobSpec hands yon serve's env to every deploy Job
for v in '"YON_TARGET", "value": "cloud"' '"YON_DOMAIN", "value": CloudDomain()' '"YON_PLATFORM", "value": CloudPlatform()'; do
  if grep -qF "$v" cmd/yon/internal/server.go; then echo "ok   deploy Jobs on cloud get $v"; else echo "FAIL deploy Jobs on cloud get $v"; FAILED=1; fi
done
check "yon-ui: runs and deploys with the pinned release, not Kind's e2e tag" \
  ".[] | select(.metadata.name == \"yon-ui\") | .spec.sources[0].helm.valuesObject.service.deployment.containers.api | .image.ref == \"$UI_REF\" and (.env | from_entries | .YON_IMAGE == \"$UI_REF\")"
check "yon-ui: a Job builds that tag into the cloud registry" \
  ".[] | select(.kind == \"Job\" and .metadata.name == \"yon-ui-build-${UI_REF##*:}\") | .metadata.namespace == \"yon-system\" and (.spec.template.spec.containers[0] | (.env | map(select(.value != null)) | from_entries | .TAG == \"${UI_REF##*:}\") and (.command[2] | test(\"name=yon-registry:5001/yon-ui:\\\\\$TAG,push=true\")))"
check "yon-ui's proxy trusts the system roots (Let's Encrypt has no ca.crt)" \
  '.[] | select(.metadata.name == "yon-ui") | [.spec.sources[0].helm.valuesObject.service.deployment.containers.proxy.args[] | select(startswith("--provider-ca-file"))] == []'
if grep -q 'name: yon-git-read' scripts/kind-up.sh; then
  echo "ok   kind-up gives the yon-ui build Job the read token on cloud"; else echo "FAIL kind-up gives the yon-ui build Job the read token on cloud"; FAILED=1; fi
check "Grafana reads only yon's and the platform's tenants" \
  '[.[] | select(.metadata.name == "kube-prometheus-stack") | .. | strings | select(test("^yon\\|"))] | length > 0 and all(. == "yon|acme")'
check "ApplicationSets read platforms/acme only" \
  '[.[] | select(.kind == "ApplicationSet") | .spec.generators[].git.directories[].path] | length == 3 and all(startswith("platforms/acme/"))'
check "project namespaces are labelled with the platform" \
  '.[] | select(.metadata.name == "projects") | .spec.template.spec.source.helm.parameters | index({"name": "platform", "value": "acme"})'
check "services trust the cloud's Keycloak" \
  '[.[] | select(.kind == "ApplicationSet" and .metadata.name != "projects") | .spec.template.spec.source.helm.parameters | index({"name": "oidcIssuer", "value": "https://keycloak.acme.example/realms/yon"})] | length == 2 and all(. != null)'
# Public TLS: Let's Encrypt over HTTP-01, staging for a first bring-up, and
# every cloud Ingress on the issuer kind-up picked. The local CA signs nothing here.
for i in letsencrypt:acme-v02 letsencrypt-staging:acme-staging-v02; do
  check "ClusterIssuer ${i%%:*}: ACME ${i#*:}, HTTP-01 via nginx, the configured email" \
    ".[] | select(.kind == \"ClusterIssuer\" and .metadata.name == \"${i%%:*}\") | .spec.acme | .server == \"https://${i#*:}.api.letsencrypt.org/directory\" and .email == \"ops@acme.example\" and .solvers == [{\"http01\": {\"ingress\": {\"ingressClassName\": \"nginx\"}}}]"
done
check "no cloud Ingress is signed by the local CA" '[.. | objects | to_entries[] | select(.key == "cert-manager.io/cluster-issuer") | .value] | length >= 2 and all(. == "letsencrypt-staging")'
check "service charts get the ACME issuer" \
  '[.[] | select(.metadata.name == "yon-ui") | .spec.sources[0]] + [.[] | select(.kind == "ApplicationSet" and .metadata.name != "projects") | .spec.template.spec.source] | map(.helm.parameters | index({"name": "clusterIssuer", "value": "letsencrypt-staging"})) | length == 3 and all(. != null)'
check "Grafana trusts the system roots for Keycloak, not the local CA" \
  '.[] | select(.metadata.name == "kube-prometheus-stack") | .spec.source.helm.valuesObject.grafana["grafana.ini"]["auth.generic_oauth"] | has("tls_client_ca") | not'
check "the cluster issuer is a chart value, defaulting to the local CA" '.clusterIssuer == "yon-ca"' "$(yq . charts/yon-service/values.yaml)"
if grep -q 'cluster-issuer: {{ .Values.clusterIssuer }}' charts/yon-service/templates/ingress.yaml; then
  echo "ok   service Ingress reads clusterIssuer"; else echo "FAIL service Ingress reads clusterIssuer"; FAILED=1; fi
if grep -q 'server.ingress.annotations.cert-manager\\.io/cluster-issuer=$YON_ACME_ISSUER' scripts/kind-up.sh; then
  echo "ok   kind-up points ArgoCD's Ingress at the ACME issuer on cloud"; else echo "FAIL kind-up points ArgoCD's Ingress at the ACME issuer on cloud"; FAILED=1; fi
# The cloud's own Keycloak realm: no Kind fixture, homelab user or platform
REALM=$(jq -c '.[] | select(.kind == "ConfigMap" and .metadata.name == "keycloak-realm") | .data["yon-realm.json"] | fromjson' <<<"$RENDER")
check "cloud realm renders" '.realm == "yon"' "$REALM"
check "no Kind fixtures or homelab people: owner is the only user" '[.users[].username] == ["owner"]' "$REALM"
check "no team-* or homelab platform groups, only yon-admins and the platform's" \
  '[.groups[].name] == ["yon-admins", "acme-admin", "acme-member", "acme-viewer"]' "$REALM"
check "self-registration off, lockout on" '.registrationAllowed == false and .bruteForceProtected == true' "$REALM"
check "the admin must set up TOTP" '.users[] | select(.groups == ["/yon-admins"]) | .requiredActions == ["CONFIGURE_TOTP"]' "$REALM"
check "no client allows the password grant" 'all(.clients[]; .directAccessGrantsEnabled == false)' "$REALM"
# kubectl through Keycloak: the realm's kubernetes client, the apiserver flags
# kind-up prints for the VM, and the bindings for the oidc: groups
check "realm has the kubernetes client: public, browser login on localhost, groups claim" \
  '.clients[] | select(.clientId == "kubernetes") | .publicClient and .standardFlowEnabled and (.redirectUris | index("http://localhost:8000/*")) and ([.protocolMappers[] | select(.config["claim.name"] == "groups")] | length == 1)' "$REALM"
# No cloud context, VM not up (ssh fails): kind-up writes the filled-in user data
H=$(mktemp -d); mkdir "$H/bin"; echo cloud > "$H/target"
printf '#!/bin/sh\nexit 255\n' > "$H/bin/ssh"; chmod +x "$H/bin/ssh"
# Only the kubeconfig work is under test: no cluster answers, and nothing waits for one
printf '#!/bin/sh\n[ "$1" = config ] || exit 1\nexec %s "$@"\n' "$(command -v kubectl)" > "$H/bin/kubectl"
printf '#!/bin/sh\n' > "$H/bin/sleep"; chmod +x "$H/bin/kubectl" "$H/bin/sleep"
cloudup() { PATH=$H/bin:$PATH YON_HOME=$H KUBECONFIG=$H/kubeconfig YON_DOMAIN=acme.example YON_PLATFORM=acme \
  YON_ACME_EMAIL=ops@acme.example YON_TS_AUTHKEY=tskey-auth-k1-SECRET bash scripts/kind-up.sh 2>&1 || true; }
INSTALL=$(cloudup)
CI=$(yq . "$H/cloud-init.yaml" 2>/dev/null || echo null)
file() { jq -r --arg p "$1" '.write_files[] | select(.path == $p) | .content' <<<"$CI"; }
check "kind-up writes the cloud-init and names it" '. != null' "$CI"
if grep -qF "$H/cloud-init.yaml" <<<"$INSTALL" && head -1 "$H/cloud-init.yaml" | grep -qx '#cloud-config' && [ "$(stat -c %a "$H/cloud-init.yaml")" = 600 ]; then
  echo "ok   cloud-init is #cloud-config, mode 600, and printed"; else echo "FAIL cloud-init is #cloud-config, mode 600, and printed"; FAILED=1; fi
K3SCFG=$(file /etc/rancher/k3s/config.yaml | yq .)
for a in oidc-issuer-url=https://keycloak.acme.example/realms/yon oidc-client-id=kubernetes oidc-username-claim=email oidc-username-prefix=oidc: oidc-groups-claim=groups oidc-groups-prefix=oidc:; do
  check "cloud-init's k3s config has --kube-apiserver-arg=$a" ".[\"kube-apiserver-arg\"] | index(\"$a\") != null" "$K3SCFG"
done
check "cloud-init's k3s config drops traefik and servicelb" '.disable == ["traefik", "servicelb"]' "$K3SCFG"
BOOT=$(file /root/yon-bootstrap.sh)
if grep -qF 'tailscale up --ssh --hostname=yon-acme --auth-key=tskey-auth-k1-SECRET' <<<"$BOOT" && grep -qF 'echo "tls-san: [$(tailscale ip -4)]" >> /etc/rancher/k3s/config.yaml' <<<"$BOOT" &&
   ! grep -q '@[A-Z_]*@' "$H/cloud-init.yaml" && ! grep -qF SECRET <<<"$INSTALL"; then
  echo "ok   cloud-init joins the tailnet as yon-<platform>, Tailscale IP as TLS SAN, key not printed"; else echo "FAIL cloud-init joins the tailnet as yon-<platform>, Tailscale IP as TLS SAN, key not printed"; FAILED=1; fi
REGISTRIES=$(file /etc/rancher/k3s/registries.yaml | yq .)
# VM up: kind-up merges its kubeconfig as context cloud, on the tailnet IP
cat > "$H/bin/ssh" <<'SH'
#!/bin/sh
case "$*" in
  *"tailscale ip"*) echo 100.64.0.9 ;;
  *) printf 'apiVersion: v1\nkind: Config\nclusters:\n- name: default\n  cluster: {server: "https://127.0.0.1:6443", certificate-authority-data: Q0E=}\nusers:\n- name: default\n  user: {token: t}\ncontexts:\n- name: default\n  context: {cluster: default, user: default}\ncurrent-context: default\n' ;;
esac
SH
cloudup >/dev/null
check "VM up: kubeconfig merged as context cloud on the tailnet IP" \
  '.contexts == [{"name": "cloud", "context": {"cluster": "cloud", "user": "cloud"}}] and .clusters[0].name == "cloud" and .clusters[0].cluster.server == "https://100.64.0.9:6443"' "$(yq . "$H/kubeconfig" 2>/dev/null || echo null)"
rm -rf "$H"
check "oidc:yon-admins is cluster-admin (addons/oidc-rbac.yaml, synced by the cloud root)" \
  '.kind == "ClusterRoleBinding" and .roleRef.name == "cluster-admin" and .subjects == [{"kind": "Group", "name": "oidc:yon-admins", "apiGroup": "rbac.authorization.k8s.io"}]' "$(yq . addons/oidc-rbac.yaml)"
check "the cloud root syncs addons/oidc-rbac.yaml" '.spec.source.directory.exclude | test("oidc-rbac") | not' "$ROOT"
check "clients redirect to the domain only" '[.clients[].redirectUris[]] | all(test("^https://[a-z]+\\.acme\\.example/|^http://localhost:"))' "$REALM"
# cloud: users and groups only added (TOTP survives), clients overwritten (realm edits land)
for re in 'defaultAction=true' 'registrationAllowed=false' '{ifResourceExists: "SKIP", users, groups}' '{ifResourceExists: "OVERWRITE", clients}'; do
  if grep -qF "$re" scripts/app-clients.sh; then echo "ok   app-clients.sh on cloud: $re"; else echo "FAIL app-clients.sh on cloud: $re"; FAILED=1; fi
done
check "ingress-nginx: Kind's chart on the host network, no host ports, node pinning or LoadBalancer" \
  ". as \$a | $(yq -c .spec.source addons/ingress-nginx.yaml) as \$k | \$a[] | select(.metadata.name == \"ingress-nginx\") | .spec.source | .chart == \$k.chart and .targetRevision == \$k.targetRevision and (.helm.valuesObject.controller | .hostNetwork == true and .dnsPolicy == \"ClusterFirstWithHostNet\" and .service.type == \"ClusterIP\" and .extraArgs == {\"publish-status-address\": \"acme.example\"} and (has(\"hostPort\") or has(\"nodeSelector\") | not))"
check "registry: yon-registry on the ClusterIP cloud-init's registries.yaml mirrors to" \
  ".[] | select(.kind == \"Service\" and .metadata.name == \"yon-registry\") | .metadata.namespace == \"yon-system\" and (\"http://\" + .spec.clusterIP + \":5000\") == $(yq -c '.mirrors["localhost:5001"].endpoint[0]' <<<"$REGISTRIES")"

# The build path: pulls need no login, so that port can't write; pushes need buildkitd's certificate
check "registry: the node's port is read-only, the push port takes certificates only" \
  '.[] | select(.kind == "ConfigMap" and .metadata.name == "registry") | .data | (."read.yml" | test("readonly: \\{ enabled: true \\}") and test(":5000")) and (."push.yml" | test("clientcas: ") and test(":5001"))'
check "registry: the read process mounts the store read-only" \
  '.[] | select(.kind == "Deployment" and .metadata.name == "registry") | .spec.template.spec.containers[] | select(.args == ["/etc/registry/read.yml"]) | .volumeMounts[] | select(.name == "data") | .readOnly == true'
check "registry: only buildkitd reaches the push port" \
  '.[] | select(.kind == "NetworkPolicy" and .metadata.name == "registry") | [.spec.ingress[] | select(any(.ports[]; .port == 5001)) | .from] == [[{"podSelector":{"matchLabels":{"app":"buildkitd"}}}]]'
check "builds reach DNS, the registry and public web ports, nothing private" \
  '.[] | select(.kind == "NetworkPolicy" and .metadata.name == "buildkitd-egress") | .spec.policyTypes == ["Egress"] and ([.spec.egress[].to[] | select(.ipBlock) | .ipBlock] == [{"cidr":"0.0.0.0/0","except":["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","100.64.0.0/10","169.254.0.0/16"]}]) and ([.spec.egress[] | select(any(.to[]; .ipBlock)) | .ports[].port] == [80,443])'
check "the root leaves buildkitd to the overlay" '.spec.source.directory.exclude | test("yon-system/buildkit.yaml")' "$ROOT"

# The business repo (optional): its argocd/ dir syncs itself; backups from $YON_HOME files
for re in 'setting YON_BUSINESS_REPO business-repo' 'argocd.argoproj.io/secret-type: repository' \
  'source: { repoURL: "$BUSINESS_REPO", targetRevision: main, path: argocd }' 'automated: { prune: true, selfHeal: true }' \
  'create secret generic yon-backup-s3 --from-file="$BACKUP"' 'WARNING: backups are OFF' \
  '[ ! -s "$YON_HOME/business-token" ] || printf' 'kubectl -n argocd delete secret business-repo --ignore-not-found'; do
  if grep -qF -- "$re" scripts/kind-up.sh; then echo "ok   kind-up on cloud: $re"; else echo "FAIL kind-up on cloud: $re"; FAILED=1; fi
done

# kind-up refuses the reserved platforms on cloud
if grep -qF 'case $YON_PLATFORM in sandbox|yon)' scripts/kind-up.sh; then
  echo "ok   kind-up refuses reserved platforms on cloud"
else
  echo "FAIL kind-up refuses reserved platforms on cloud"; FAILED=1
fi

# Hardening, enforced: a project or platform service asking for every host
# grant gets none, Pod Security restricted and default-deny egress. Rendered
# with ArgoCD's precedence: valueFiles < valuesObject < parameters.
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/project.yaml" <<YAML
project:
  name: shop
  privileged: true
  hostPaths: [/etc]
  hostPorts: ["22"]
  restrictEgress: false
  volumes:
    data: { path: /root }
YAML
cat > "$TMP/service.yaml" <<YAML
service:
  name: web
  privileged: true
  hostPaths: [/etc]
  hostPorts: ["22"]
  ports: [{ name: http, port: 8080 }]
  deployment: { containers: { app: { image: { ref: localhost:5001/web:1 } } } }
YAML
render() { # appset chart values-file
  local helm sets=()
  helm=$(jq -c --arg n "$1" '.[] | select(.kind == "ApplicationSet" and .metadata.name == $n) | .spec.template.spec.source.helm' <<<"$RENDER")
  jq '.valuesObject' <<<"$helm" > "$TMP/vo.json"
  while read -r kv; do sets+=(--set "$kv"); done < <(jq -r '.parameters[] | "\(.name)=\(.value | sub("\\{\\{.*\\}\\}"; "shop"))"' <<<"$helm")
  helm template x "charts/$2" -f "$3" -f "$TMP/vo.json" "${sets[@]}" | yq -s -c '[.[] | select(. != null)]'
}
for r in "projects yon-project $TMP/project.yaml" "services yon-service $TMP/service.yaml"; do
  set -- $r
  OUT=$(render "$@") || { echo "FAIL $1 renders"; FAILED=1; continue; }
  check "$1: namespace enforces Pod Security restricted" \
    '.[] | select(.kind == "Namespace") | .metadata.labels["pod-security.kubernetes.io/enforce"] == "restricted"'
  check "$1: empty guard grants (no privileged, host paths or ports)" \
    '.[] | select(.kind == "Namespace") | (.metadata.labels["yon.dev/privileged"] // null) == null and ((.metadata.annotations // {}) | keys | map(select(startswith("yon.dev/"))) == [])'
done
# Pod Security restricted, per container: a plain yon add service (no
# securityContext of its own) with a sidecar and a job passes on cloud, in a
# platform service's namespace and a project's. Pod-level fields count for
# every container, as admission reads them.
cat > "$TMP/app.yaml" <<YAML
service:
  name: app
  ports: [{ name: http, port: 8080 }]
  pod: { securityContext: { runAsUser: 1000 } }
  deployment:
    initContainers: { proxy: { image: { ref: localhost:5001/proxy:1 }, restartPolicy: Always } }
    containers: { app: { image: { ref: localhost:5001/app:1 } } }
  jobs: { nightly: { schedule: "0 2 * * *", containers: { task: { image: { ref: localhost:5001/app:1 } } } } }
YAML
RESTRICTED='[.[] | (.spec.template.spec // .spec.jobTemplate.spec.template.spec // empty) | .securityContext as $p
  | (.containers + (.initContainers // []))[] | ($p + .securityContext)
  | .runAsNonRoot == true and .allowPrivilegeEscalation == false and .capabilities.drop == ["ALL"]
    and .seccompProfile.type == "RuntimeDefault" and (.runAsUser | type == "number" and . != 0) and $p.fsGroup == 65532]
  | length == 3 and all'
for a in services project-services; do
  OUT=$(render "$a" yon-service "$TMP/app.yaml") || { echo "FAIL $a renders"; FAILED=1; continue; }
  check "$a: every container (sidecar and job too) passes Pod Security restricted" "$RESTRICTED"
  check "$a: the service's own runAsUser wins over the 65532 default" \
    '[.[] | select(.kind == "Deployment") | .spec.template.spec.securityContext.runAsUser] == [1000]'
done
OUT=$(helm template x charts/yon-service -f "$TMP/app.yaml" | yq -s -c '[.[] | select(. != null)]')
check "Kind and the homelab (podSecurity unset) get only the service's own securityContext" \
  '[.. | objects | select(has("image") and has("securityContext"))] == [] and ([.[] | (.spec.template.spec // .spec.jobTemplate.spec.template.spec // empty) | .securityContext] == [{"runAsUser": 1000}, {"runAsUser": 1000}])'

OUT=$(render projects yon-project "$TMP/project.yaml")
check "projects: the platform's oidc: groups get RoleBindings" \
  '[.[] | select(.kind == "RoleBinding") | .subjects[].name] | (index("oidc:acme-admin") != null) and (index("oidc:acme-member") != null) and (index("oidc:acme-viewer") != null)'
check "projects: default-deny egress" '[.[] | select(.kind == "NetworkPolicy") | .metadata.name] | index("restrict-egress") != null'
check "projects: no hostPath PersistentVolume" '[.[] | select(.kind == "PersistentVolume")] == []'
# Kind's and the homelab's renders keep no label (the chart default is empty)
check "charts default to no Pod Security label" '.podSecurity == ""' "$(yq . charts/yon-project/values.yaml)"
check "service chart defaults to no Pod Security label" '.podSecurity == ""' "$(yq . charts/yon-service/values.yaml)"

exit $FAILED
