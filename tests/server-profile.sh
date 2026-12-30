#!/usr/bin/env bash
set -euo pipefail
# Static checks for the server target: clusters/server.yaml roots the shared
# addons (minus what names Kind's hosts) plus clusters/server/addons, rendered
# here as ArgoCD would for two made-up servers: "cloud" (Let's Encrypt,
# Tailscale) and "onprem" (yon-ca, admin-ssh). Needs yq (the jq wrapper) and
# jsonnet (mise.toml). Never talks to a cluster.
cd "$(dirname "$0")/.."

FAILED=0
OUT='' W=''
check() { # description jq-expr [json]
  if jq -e "$2" <<<"${3:-$OUT}" >/dev/null 2>&1; then
    echo "ok   $W$1"
  else
    echo "FAIL $W$1"; FAILED=1
  fi
}

# Root apps: the shared root's settings, its own excludes, and an overlay that
# gets the domain and platform only as extVars kind-up fills in.
SERVER=$(yq -s . clusters/server.yaml)
ROOT=$(echo "$SERVER" | yq '.[] | select(.metadata.name == "root")')
OVERLAY=$(echo "$SERVER" | yq '.[] | select(.metadata.name == "root-server")')
check "server.yaml holds the two root Applications, both at the release" 'length == 2 and all(.kind == "Application" and .spec.source.targetRevision == "@YON_RELEASE@")' "$SERVER"
check "root: addons, recursive, same syncPolicy as Kind's" \
  ". as \$r | $(yq -c . clusters/kind.yaml) as \$k | \$r.spec.source.path == \"addons\" and \$r.spec.source.directory.recurse and \$r.spec.syncPolicy == \$k.spec.syncPolicy" "$ROOT"
for f in ingress-nginx.yaml services.yaml projects.yaml project-services.yaml kube-prometheus-stack.yaml keycloak/ingress.yaml keycloak/realm.yaml yon-system/yon-ui.yaml 'yon-system/yon-ui/*'; do
  re=$(sed 's/[.*]/\\\\&/g' <<<"$f")
  check "root excludes $f (Kind's hosts or platform)" \
    ".spec.source.directory.exclude | test(\"(^|[{,])${re}([},]|\$)\")" "$ROOT"
done
check "overlay: clusters/server/addons, recursive, settings as kind-up's placeholders" \
  '.spec.source.path == "clusters/server/addons" and .spec.source.directory.recurse and ([.spec.source.directory.jsonnet.extVars[] | {(.name): .value}] | add) == {"domain": "@YON_DOMAIN@", "platform": "@YON_PLATFORM@", "acmeEmail": "@YON_ACME_EMAIL@", "issuer": "@YON_ISSUER@", "site": "@YON_SITE@", "adminCidrs": "@YON_ADMIN_CIDRS@", "nodeIP": "@YON_NODE_IP@", "platformRepo": "@YON_REPO_URL@", "release": "@YON_RELEASE@"}' "$OVERLAY"

# Nothing of the homelab: no k3s overlay file, platform, LAN name or host path.
if grep -rnE 'clusters/k3s|\.home\b|/mnt/hdd|10\.88\.|platforms/[a-z]' clusters/server.yaml clusters/server | grep -v '^[^:]*:[0-9]*: *\(#\|//\)'; then
  echo "FAIL server files reference the homelab"; FAILED=1
else
  echo "ok   server files reference no homelab file, platform or host"
fi
# The shared addons the server root still syncs read no homelab platform either
SHARED=$(find addons -name '*.yaml' | grep -vE '^addons/(ingress-nginx|services|projects|project-services|kube-prometheus-stack)\.yaml$|^addons/keycloak/(ingress|realm)\.yaml$|^addons/yon-system/yon-ui(\.yaml|/)')
if grep -nE 'platforms/[a-z]|clusters/k3s' $SHARED | grep -v ':[0-9]*: *#'; then
  echo "FAIL a shared addon the server syncs reads a homelab or Kind platform"; FAILED=1
else
  echo "ok   shared addons on the server read no homelab or Kind platform"
fi

# One release: no second pin
PINS=$(grep -rnE "['\"](yon-(service|project)-)?v[0-9]+\.[0-9]+\.[0-9]+['\"]" clusters/server.yaml clusters/server/addons/*sonnet || true)
if [[ $(cat clusters/server/release) =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && -z $PINS ]]; then
  echo "ok   clusters/server/release is a tag, and the only pin of this repo"; else echo "FAIL clusters/server/release is a tag, and the only pin of this repo $PINS"; FAILED=1; fi

# The overlay as ArgoCD renders it: .jsonnet with the extVars, plus plain YAML
APPS_REPO=https://github.com/acme/platform.git
YON_URL=https://github.com/Jabril-Mahamud/yon.git
TAILNET=100.64.0.0/10,fd7a:115c:a1e0::/48,127.0.0.1/32,::1/128
for P in cloud onprem; do
W="$P: "
case $P in
  cloud) ISSUER=letsencrypt-staging SITE=local CIDRS=$TAILNET NODE=203.0.113.9 ;;
  onprem) ISSUER=yon-ca SITE=office CIDRS=192.168.1.0/24 NODE=192.168.1.10 ;;
esac
RENDER='[]'
for f in $(find clusters/server/addons -name '*.jsonnet' -o -name '*.yaml' | sort); do
  case $f in
    *.jsonnet) doc=$(jsonnet -V domain=acme.example -V platform=acme -V acmeEmail=ops@acme.example -V issuer=$ISSUER \
      -V site=$SITE -V adminCidrs=$CIDRS -V nodeIP=$NODE -V platformRepo=$APPS_REPO -V release=v9.8.7 "$f") || { echo "FAIL $W$f renders"; FAILED=1; continue; } ;;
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
check "yon-ui on the domain, trusting the server's Keycloak" \
  '.[] | select(.metadata.name == "yon-ui") | .spec.sources[0].helm | .valuesObject.service.endpoints.internal.hosts == ["yon.acme.example"] and .valuesObject.service.hosts == ["yon.acme.example"] and (.parameters | index({"name": "oidcIssuer", "value": "https://keycloak.acme.example/realms/yon"}))'
# Keycloak's admin console off the internet: admin-cidrs only
KC='.[] | select(.kind == "Ingress" and .metadata.namespace == "keycloak")'
check "keycloak: the public Ingress serves only the yon realm and /resources, no allowlist" \
  "$KC | select(.metadata.name == \"keycloak\") | [.spec.rules[].http.paths[].path] == [\"/realms/yon\", \"/resources\"] and (.metadata.annotations | has(\"nginx.ingress.kubernetes.io/whitelist-source-range\") | not)"
check "keycloak: /admin and /realms/master allowlisted to admin-cidrs" \
  "$KC | select(.metadata.name == \"keycloak-admin\") | [.spec.rules[].http.paths[].path] == [\"/admin\", \"/realms/master\"] and .metadata.annotations[\"nginx.ingress.kubernetes.io/whitelist-source-range\"] == \"$CIDRS\" and (.metadata.annotations | has(\"cert-manager.io/cluster-issuer\") | not)"
check "keycloak: no other path on its host" "[$KC | .spec.rules[].http.paths[].path] | length == 4"
TR='.[] | select(.metadata.name == "traefik") | .spec.source.helm.valuesObject'
check "traefik: client IPs reach the allowlist (host network, trusts no forwarded headers, look-alikes or PROXY protocol)" \
  "$TR | .hostNetwork == true and .global.aliasHeadersStrategy == \"delete\" and ([.ports[] | has(\"forwardedHeaders\") or has(\"proxyProtocol\")] | any | not)"
UI_REF=localhost:5001/yon-ui:v9.8.7
check "yon-ui: deploy Jobs get YON_TARGET=server, the domain, platform and site" \
  '.[] | select(.metadata.name == "yon-ui") | .spec.sources[0].helm.valuesObject.service.deployment.containers.api.env | from_entries | .YON_TARGET == "server" and .YON_DOMAIN == "acme.example" and .YON_PLATFORM == "acme" and .YON_SITE == "'$SITE'"'
check "yon-ui: deploy Jobs commit to the business's repo, the image build reads YON's" \
  '([.[] | select(.metadata.name == "yon-ui") | .spec.sources[0].helm.valuesObject.service.deployment.containers.api.env[] | select(.name == "YON_REPO") | .value] == ["'$APPS_REPO'"]) and ([.[] | select(.kind == "Job") | .spec.template.spec.containers[0].env[] | select(.name == "YON_REPO") | .value] == ["'$YON_URL'"])'
check "yon-ui: chart, RBAC and image are all the release" \
  ".[] | select(.metadata.name == \"yon-ui\") | .spec | ([.sources[].targetRevision] == [\"v9.8.7\", \"v9.8.7\"]) and (.sources[0].helm.valuesObject.service.deployment.containers.api | .image.ref == \"$UI_REF\" and (.env | from_entries | .YON_IMAGE == \"$UI_REF\"))"
check "yon-ui: a Job builds that tag into the server's registry" \
  ".[] | select(.kind == \"Job\" and .metadata.name == \"yon-ui-build-${UI_REF##*:}\") | .metadata.namespace == \"yon-system\" and (.spec.template.spec.containers[0] | (.env | map(select(.value != null)) | from_entries | .TAG == \"${UI_REF##*:}\") and (.command[2] | test(\"name=yon-registry:5001/yon-ui:\\\\\$TAG,push=true\")))"
# Trust: the system roots for Let's Encrypt, the local CA as on Kind for yon-ca
if [ $ISSUER = yon-ca ]; then PROXY_CA='["--provider-ca-file=/etc/yon-ca/ca.crt"]' GRAFANA_CA='"/etc/secrets/grafana-oidc/ca.crt"'; else PROXY_CA='[]' GRAFANA_CA=null; fi
check "yon-ui's proxy trusts Keycloak's CA (service.yaml's args, unless overridden)" \
  ".[] | select(.metadata.name == \"yon-ui\") | [(.spec.sources[0].helm.valuesObject.service.deployment.containers.proxy.args // $(yq -c .service.deployment.containers.proxy.args addons/yon-system/yon-ui/service.yaml))[] | select(startswith(\"--provider-ca-file\"))] == $PROXY_CA"
check "Grafana trusts Keycloak's CA" \
  ".[] | select(.metadata.name == \"kube-prometheus-stack\") | .spec.source.helm.valuesObject.grafana[\"grafana.ini\"][\"auth.generic_oauth\"].tls_client_ca == $GRAFANA_CA"
check "Grafana reads only yon's and the platform's tenants" \
  '[.[] | select(.metadata.name == "kube-prometheus-stack") | .. | strings | select(test("^yon\\|"))] | length > 0 and all(. == "yon|acme")'
check "ApplicationSets read platforms/acme of the business's repo only, and services only where this site's folder is" \
  "[.[] | select(.kind == \"ApplicationSet\") | {(.metadata.name): .spec.generators[].git | select(.repoURL == \"$APPS_REPO\") | [.revision, .directories[].path]}] | add == {projects: [\"main\", \"platforms/acme/projects/*\"], services: [\"main\", \"platforms/acme/services/*/$SITE\"], \"project-services\": [\"main\", \"platforms/acme/projects/*/services/*/$SITE\"]}"
check "ApplicationSets: charts from YON's release, values from the business's main" \
  "[.[] | select(.kind == \"ApplicationSet\") | .spec.template.spec.sources | length == 2 and (.[0] | .repoURL == \"$YON_URL\" and .targetRevision == \"v9.8.7\" and (.path | startswith(\"charts/\"))) and .[1] == {repoURL: \"$APPS_REPO\", targetRevision: \"main\", ref: \"values\"}] | length == 3 and all"
check "a project's services run in its own AppProject, made a wave earlier by its default-project app" \
  '[.[] | select(.kind == "ApplicationSet") | {(.metadata.name): [.spec.template.spec.project, .metadata.annotations["argocd.argoproj.io/sync-wave"]]}] | add == {projects: ["default", "7"], services: ["default", "7"], "project-services": ["{{index .path.segments 3}}", "8"]}'
# Go templates filled in as ArgoCD would for one directory
apps() { # appset directory -> name, namespace and value files
  jq -c --arg n "$1" --arg d "$2" '($d | split("/")) as $s | .[] | select(.kind == "ApplicationSet" and .metadata.name == $n) | .spec.template
    | [.metadata.name, .spec.destination.namespace, .spec.sources[0].helm.valueFiles[]]
    | map(gsub("\\{\\{ *index \\.path\\.segments (?<i>[0-9]) *\\}\\}"; $s[.i | tonumber]) | gsub("\\{\\{ *\\.path\\.basename *\\}\\}"; $s[-1]))' <<<"$RENDER"
}
# service.yaml first: yon status and yon rm find a service's app by it
check "names and namespaces as before sites, values from the site's folder" \
  ". == [[\"project-shop\", \"shop\", \"\$values/platforms/acme/projects/shop/project.yaml\"], [\"api\", \"api\", \"\$values/platforms/acme/services/api/service.yaml\", \"\$values/platforms/acme/services/api/$SITE/values.yaml\"], [\"shop-web\", \"shop\", \"\$values/platforms/acme/projects/shop/services/web/service.yaml\", \"\$values/platforms/acme/projects/shop/services/web/$SITE/values.yaml\"]]" \
  "$( (apps projects platforms/acme/projects/shop; apps services platforms/acme/services/api/$SITE; apps project-services platforms/acme/projects/shop/services/web/$SITE) | jq -sc .)"
check "a dropped app orphans its resources (its database claim among them): yon rm deletes them" \
  '[.[] | select(.kind == "ApplicationSet") | .spec.syncPolicy.preserveResourcesOnDeletion] == [true, true, true]'
check "a platform service can't grant itself hostnames (addons/host-guard.yaml)" \
  '.[] | select(.kind == "ApplicationSet" and .metadata.name == "services") | .spec.template.spec.sources[0].helm.valuesObject.service.hosts == []'
check "project namespaces are labelled with the platform" \
  '.[] | select(.metadata.name == "projects") | .spec.template.spec.sources[0].helm.parameters | index({"name": "platform", "value": "acme"})'
check "services trust the server's Keycloak" \
  '[.[] | select(.kind == "ApplicationSet" and .metadata.name != "projects") | .spec.template.spec.sources[0].helm.parameters | index({"name": "oidcIssuer", "value": "https://keycloak.acme.example/realms/yon"})] | length == 2 and all(. != null)'
# TLS: Let's Encrypt over HTTP-01 (staging for a first bring-up), or no public
# issuer at all, and every Ingress on the one kind-up picked.
if [ $ISSUER = yon-ca ]; then
  check "no ACME issuer: nothing calls Let's Encrypt" '[.[] | select(.kind == "ClusterIssuer")] == []'
else
  for i in letsencrypt:acme-v02 letsencrypt-staging:acme-staging-v02; do
    check "ClusterIssuer ${i%%:*}: ACME ${i#*:}, HTTP-01 via nginx (no NodePort: projects have none), the configured email" \
      ".[] | select(.kind == \"ClusterIssuer\" and .metadata.name == \"${i%%:*}\") | .spec.acme | .server == \"https://${i#*:}.api.letsencrypt.org/directory\" and .email == \"ops@acme.example\" and .solvers == [{\"http01\": {\"ingress\": {\"ingressClassName\": \"nginx\", \"serviceType\": \"ClusterIP\"}}}]"
  done
fi
check "every Ingress is signed by $ISSUER" "[.. | objects | to_entries[] | select(.key == \"cert-manager.io/cluster-issuer\") | .value] | length >= 2 and all(. == \"$ISSUER\")"
check "service charts get $ISSUER" \
  "[.[] | select(.metadata.name == \"yon-ui\") | .spec.sources[0]] + [.[] | select(.kind == \"ApplicationSet\" and .metadata.name != \"projects\") | .spec.template.spec.sources[0]] | map(.helm.parameters | index({\"name\": \"clusterIssuer\", \"value\": \"$ISSUER\"})) | length == 3 and all(. != null)"
# The server's own Keycloak realm: no Kind fixture, homelab user or platform
REALM=$(jq -c '.[] | select(.kind == "ConfigMap" and .metadata.name == "keycloak-realm") | .data["yon-realm.json"] | fromjson' <<<"$RENDER")
check "realm renders" '.realm == "yon"' "$REALM"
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
check "clients redirect to the domain only" '[.clients[].redirectUris[]] | all(test("^https://[a-z]+\\.acme\\.example/|^http://localhost:"))' "$REALM"
check "one ingress: Traefik as class nginx, naming the domain; ingress-nginx is gone" \
  "([.[] | select(.metadata.name == \"ingress-nginx\")] == []) and ($TR | .ingressClass.name == \"nginx\" and .hostNetwork and (.providers.kubernetesIngressNGINX | .enabled and .ingressClassByName and .publishStatusAddress == \"acme.example\"))"
check "traefik: reads Ingresses only (host-guard sees no other route), no ExternalName, health check on loopback" \
  "$TR | (.providers | .kubernetesCRD.enabled == false and .kubernetesIngress.enabled == false and .kubernetesIngressNGINX.disableSvcExternalName and (has(\"kubernetesGateway\") | not)) and .ports.traefik.hostIP == \"127.0.0.1\" and .api.dashboard == false"
check "traefik: a restarting app does not hang requests" \
  "$TR | .providers.kubernetesIngressNGINX.proxyConnectTimeout == 1 and .additionalArguments == [\"--providers.providersThrottleDuration=200ms\"]"
check "traefik: root only to bind 80 and 443" "$TR | .securityContext.capabilities == {\"drop\": [\"ALL\"], \"add\": [\"NET_BIND_SERVICE\"]}"
done
W=''

# yon add fails on a server without YON_DOMAIN: Server.jobSpec hands yon serve's env to every deploy Job
for v in '"YON_TARGET", "value": "server"' '"YON_DOMAIN", "value": ServerDomain()' '"YON_PLATFORM", "value": ServerPlatform()' '"YON_SITE", "value": Site()'; do
  if grep -qF "$v" cmd/yon/internal/server.go; then echo "ok   deploy Jobs on a server get $v"; else echo "FAIL deploy Jobs on a server get $v"; FAILED=1; fi
done
if grep -q 'name: yon-git-read' scripts/kind-up.sh; then
  echo "ok   kind-up gives the yon-ui build Job the read token on a server"; else echo "FAIL kind-up gives the yon-ui build Job the read token on a server"; FAILED=1; fi
check "the cluster issuer is a chart value, defaulting to the local CA" '.clusterIssuer == "yon-ca"' "$(yq . charts/yon-service/values.yaml)"
if grep -q 'cluster-issuer: {{ .Values.clusterIssuer }}' charts/yon-service/templates/ingress.yaml; then
  echo "ok   service Ingress reads clusterIssuer"; else echo "FAIL service Ingress reads clusterIssuer"; FAILED=1; fi
# yon up for real, both ways, with every tool that would leave this machine
# faked: first nothing answers over ssh, then a k3s does.
H=$(mktemp -d); trap 'rm -rf "$H"' EXIT
mkdir "$H/bin"; export H
KUBECTL=$(command -v kubectl)
cat > "$H/bin/kubectl" <<SH
#!/bin/sh
case "\$*" in
  config*) exec $KUBECTL "\$@" ;;
  *"get application root-server"*) cat "$H/there" 2>/dev/null ;;
  *"get nodes"*) echo "fd00::10 192.168.1.10" ;;
  # app-clients.sh's first real call: stop there, or let CLIENTS see the rest
  *"rollout status"*) [ -n "\$CLIENTS" ] ;;
  *"exec -i deploy/keycloak"*) cat >> "$H/clients" ;;
  *" patch "*) cat > /dev/null ;; # unread stdin would be a SIGPIPE for jq
  *"-f -"*) cat >> "$H/log"; echo --- >> "$H/log" ;;
esac
SH
cat > "$H/bin/helm" <<'SH'
#!/bin/sh
echo "helm $*" >> "$H/helm"
for a in "$@"; do case $a in configs.cm.oidc*=*) cat "${a#*=}" > "$H/oidc" ;; esac; done
SH
cat > "$H/bin/ssh" <<'SH'
#!/bin/sh
echo "ssh $*" >> "$H/ssh"
[ -e "$H/k3s-up" ] || exit 255
case "$*" in
  *"tailscale ip"*) echo 100.64.0.9 ;;
  *"&& echo "*) for a; do :; done; echo "${a##*echo }" ;;
  *) printf 'apiVersion: v1\nkind: Config\nclusters:\n- name: default\n  cluster: {server: "https://127.0.0.1:6443", certificate-authority-data: Q0E=}\nusers:\n- name: default\n  user: {token: t}\ncontexts:\n- name: default\n  context: {cluster: default, user: default}\ncurrent-context: default\n' ;;
esac
SH
printf '#!/bin/sh\n' > "$H/bin/sleep"
# What bootstrap.sh calls on the machine
printf '#!/bin/sh\necho 0\n' > "$H/bin/id"
printf '#!/bin/sh\necho "echo ran $* >> %s/installed"\n' "$H" > "$H/bin/curl"
printf '#!/bin/sh\necho "$*" >> %s/tailscale\n[ "$1" != ip ] || echo 100.64.0.9\n' "$H" > "$H/bin/tailscale"
printf '#!/bin/sh\necho "$*" >> %s/apt\n' "$H" > "$H/bin/apt-get"
printf '#!/bin/sh\necho "$*" >> %s/systemctl\n' "$H" > "$H/bin/systemctl"
chmod +x "$H"/bin/*
# The caller's own settings must not leak in
unset YON_DOMAIN YON_PLATFORM YON_SITE YON_ISSUER YON_ACME_EMAIL YON_ADMIN_SSH YON_ADMIN_CIDRS YON_RELEASE YON_VM YON_TS_AUTHKEY YON_REPO_URL CLIENTS
up() { # home [ENV=value...]
  env PATH="$H/bin:$PATH" YON_HOME="$H/$1" KUBECONFIG="$H/$1/kubeconfig" "${@:2}" bash scripts/kind-up.sh 2>&1; }
ok() { if "${@:2}" >/dev/null 2>&1; then echo "ok   $W$1"; else echo "FAIL $W$1"; FAILED=1; fi; }
no() { ! "$@"; }
home() { mkdir "$H/$1"; echo server > "$H/$1/target"; echo acme.example > "$H/$1/domain"; echo acme > "$H/$1/platform"; echo $APPS_REPO > "$H/$1/repo"; }
home cloud; echo ops@acme.example > "$H/cloud/acme-email"; echo tskey-auth-k1-SECRET > "$H/cloud/tailscale-authkey"
home onprem; echo yon-ca > "$H/onprem/issuer"; echo admin@192.168.1.10 > "$H/onprem/admin-ssh"
echo office > "$H/onprem/site"; echo 192.168.1.0/24,127.0.0.1/32 > "$H/onprem/admin-cidrs"
RELEASE=$(cat clusters/server/release)
VARS='[.spec.source.directory.jsonnet.extVars[] | {(.name): .value}] | add'
for P in cloud onprem; do
  W="$P: "; B=$H/$P/bootstrap.sh
  rm -f "$H/k3s-up" "$H/log" "$H/helm" "$H/oidc" "$H/ssh" "$H/installed" "$H/tailscale"
  SAID=$(up $P || true)
  ok "no k3s yet: writes the bootstrap script, mode 600, and names it" [ "$(stat -c %a "$B") $(grep -cF "$B" <<<"$SAID")" = "600 2" ]
  ok "... no secret printed, no placeholder left" no grep -qE 'SECRET|@[A-Z_]+@' <(echo "$SAID"; sed 's/tskey.*//' "$B")
  # The script itself, on a fake machine
  mkdir "$H/$P/etc"; sed "s|^CONF=.*|CONF=$H/$P/etc|; s|^APT=.*|APT=$H/$P/etc|; s|^LOGS=.*|LOGS=$H/$P/logs|" "$B" > "$H/$P/boot"
  ok "the bootstrap runs" env PATH="$H/bin:$PATH" bash "$H/$P/boot"
  ok "... and again" env PATH="$H/bin:$PATH" bash "$H/$P/boot"
  ok "... installs k3s" grep -q get.k3s.io "$H/installed"
  K3SCFG=$(yq . "$H/$P/etc/config.yaml")
  check "k3s: no traefik or servicelb, logins from this domain's Keycloak" \
    '.disable == ["traefik", "servicelb"] and (.["kube-apiserver-arg"] | contains(["oidc-issuer-url=https://keycloak.acme.example/realms/yon", "oidc-client-id=kubernetes", "oidc-username-claim=email", "oidc-username-prefix=oidc:", "oidc-groups-claim=groups", "oidc-groups-prefix=oidc:"]))' "$K3SCFG"
  check "k3s: Secrets encrypted at rest" '."secrets-encryption" == true' "$K3SCFG"
  check "k3s: audit log on, by our policy, for 30 days" \
    ".[\"kube-apiserver-arg\"] | contains([\"audit-policy-file=$H/$P/etc/audit.yaml\", \"audit-log-path=$H/$P/logs/audit.log\", \"audit-log-maxage=30\", \"audit-log-compress=true\"])" "$K3SCFG"
  AUDIT=$(yq . "$H/$P/etc/audit.yaml")
  check "audit: never a request's content (it would hold secret values)" '[.rules[].level] | unique == ["Metadata", "None"]' "$AUDIT"
  check "audit: secrets and shells logged before any reads are dropped" \
    '(.rules | map(.level == "Metadata" and ([.resources[]?.resources[]?] | contains(["secrets", "pods/exec"]))) | index(true)) < (.rules | map(.level == "None" and .verbs != null) | index(true)) and .rules[-1] == {level: "Metadata"}' "$AUDIT"
  ok "security updates: installed, nightly, with a reboot when one needs it" eval \
    'grep -q "install .*unattended-upgrades" "$H/apt" && grep -q "enable --now .*apt-daily-upgrade.timer" "$H/systemctl" && grep -q "Unattended-Upgrade \"1\"" "$H/$P/etc/52yon-unattended-upgrades" && grep -q "Automatic-Reboot \"true\"" "$H/$P/etc/52yon-unattended-upgrades"'
  REGISTRIES=$(yq . "$H/$P/etc/registries.yaml")
  touch "$H/k3s-up"
  if [ $P = cloud ]; then
    ADDR=100.64.0.9 ISSUER=letsencrypt SITE=local CIDRS=$TAILNET EMAIL=ops@acme.example
    ok "joins the tailnet as yon-<platform>" grep -qx 'up --ssh --hostname=yon-acme --auth-key=tskey-auth-k1-SECRET' "$H/tailscale"
    check "the system roots verify Keycloak for the apiserver" '.["kube-apiserver-arg"] | map(select(startswith("oidc-ca-file"))) == []' "$K3SCFG"
  else
    ADDR=192.168.1.10 ISSUER=yon-ca SITE=office CIDRS=192.168.1.0/24,127.0.0.1/32 EMAIL=owner@acme.example
    ok "no Tailscale" [ ! -e "$H/tailscale" ]
    check "the apiserver trusts the YON CA for Keycloak" ".[\"kube-apiserver-arg\"] | index(\"oidc-ca-file=$H/$P/etc/yon-ca.crt\") != null" "$K3SCFG"
    ok "... that very certificate, and never its key" cmp "$H/$P/etc/yon-ca.crt" "$H/$P/ca/ca.crt"
  fi
  check "the address kubectl uses is a TLS SAN" ".\"tls-san\" == [\"$ADDR\"]" "$K3SCFG"

  up $P > "$H/out" || true
  check "k3s up: kubeconfig merged as context server on $ADDR" \
    ".contexts == [{\"name\": \"server\", \"context\": {\"cluster\": \"server\", \"user\": \"server\"}}] and .clusters[0].name == \"server\" and .clusters[0].cluster.server == \"https://$ADDR:6443\"" "$(yq . "$H/$P/kubeconfig")"
  APPLIED=$(yq -s -c '[.[] | select(.kind == "Application")]' "$H/log")
  check "both roots applied at clusters/server/release, no placeholder left" \
    "[.[] | select(.metadata.name | startswith(\"root\")) | .spec.source.targetRevision] == [\"$RELEASE\", \"$RELEASE\"] and ([.. | strings | select(test(\"@YON_\"))] == [])" "$APPLIED"
  check "the overlay gets this server's settings" \
    ".[] | select(.metadata.name == \"root-server\") | $VARS == {domain: \"acme.example\", platform: \"acme\", acmeEmail: \"$EMAIL\", issuer: \"$ISSUER\", site: \"$SITE\", adminCidrs: \"$CIDRS\", nodeIP: \"192.168.1.10\", platformRepo: \"$APPS_REPO\", release: \"$RELEASE\"}" "$APPLIED"
  ok "ArgoCD: on the domain, signed by $ISSUER" grep -qF "server.ingress.hostname=argocd.acme.example --set server.ingress.annotations.cert-manager\.io/cluster-issuer=$ISSUER " "$H/helm"
  check "ArgoCD: rootCA only with yon-ca" "(.rootCA != null) == $([ $ISSUER = yon-ca ] && echo true || echo false)" "$(yq . "$H/oidc")"
done
TOKENS='[.[] | select(.kind == "Secret" and .metadata.name == "platform-repo") | .stringData | [.url, .password]]'
check "no token: no repository Secret (it would shadow yon-repo-creds)" "$TOKENS == []" "$(yq -s . "$H/log")"
echo TOKEN > "$H/onprem/repo-token"; : > "$H/log"; up onprem >/dev/null || true
check "a private business repo: ArgoCD reads it with repo-token" "$TOKENS == [[\"$APPS_REPO\", \"TOKEN\"]]" "$(yq -s . "$H/log")"
ok "an admin who isn't root reads the kubeconfig through sudo" grep -qF 'admin@192.168.1.10 sudo -n cat /etc/rancher/k3s/k3s.yaml' "$H/ssh"
W=''
# YON_RELEASE overrides the file for a rehearsal
: > "$H/log"; up cloud YON_RELEASE=v9.9.9-rc1 >/dev/null || true
check "YON_RELEASE wins over the file, everywhere" '[.[] | select(.kind == "Application") | .spec.source | .targetRevision, (.directory.jsonnet.extVars[]? | select(.name == "release") | .value)] == ["v9.9.9-rc1", "v9.9.9-rc1", "v9.9.9-rc1"]' "$(yq -s . "$H/log")"
# Two sites, one kubeconfig: the second must not land on the first's cluster
printf other.example > "$H/there"; : > "$H/log"
ok "refuses a context that is another domain's cluster" grep -q 'is the cluster of other.example' <(up cloud || true)
ok "... having applied nothing" [ ! -s "$H/log" ]
rm "$H/there"
echo 'cluster-init: true' > "$H/cloud/etc/config.yaml"
ok "the bootstrap leaves a k3s that isn't YON's alone" no env PATH="$H/bin:$PATH" bash "$H/cloud/boot"
ok "... its config untouched" grep -qx 'cluster-init: true' "$H/cloud/etc/config.yaml"

# Bad values: refused, by name, before anything is written or applied
home bad; echo ops@acme.example > "$H/bad/acme-email"; echo tskey-auth-k1 > "$H/bad/tailscale-authkey"
rm "$H/k3s-up"; : > "$H/log"
NL=$'\n'
while IFS= read -r kv; do
  ok "refused: $kv" grep -q "^server: .*${kv%%=*}" <(up bad "${kv//'\n'/$NL}")
done <<'BAD'
YON_DOMAIN=acme
YON_DOMAIN=acme..example
YON_DOMAIN=acme.example|e id
YON_DOMAIN=acme.example"
YON_PLATFORM=../acme
YON_PLATFORM=sandbox
YON_PLATFORM=yon
YON_SITE=*
YON_SITE=../local
YON_SITE=a/b
YON_SITE=office"
YON_SITE=office\nx
YON_REPO_URL=git@github.com:acme/platform.git
YON_REPO_URL=https://h/a"b
YON_REPO_URL=https://x:tok@github.com/acme/platform
YON_REPO_URL=https://github.com/Jabril-Mahamud/yon.git
YON_REPO_URL=https://github.com/jabril-mahamud/YON
YON_REPO_URL=https://github.com/Jabril-Mahamud/yon/
YON_ISSUER=selfsigned
YON_ACME_EMAIL=ops
YON_ACME_EMAIL=o"ps@acme.example
YON_ACME_EMAIL=ops&@acme.example
YON_ADMIN_SSH=192.168.1.10
YON_ADMIN_SSH=-oProxyCommand=id@host
YON_ADMIN_SSH=root@-host
YON_ADMIN_SSH=root@host;id
YON_ADMIN_SSH=root@host id
YON_ADMIN_CIDRS=0.0.0.0/0
YON_ADMIN_CIDRS=10.0.0.0/8,::/0
YON_ADMIN_CIDRS=10.0.0.999/32
YON_ADMIN_CIDRS=10.0.0.1/8
YON_ADMIN_CIDRS=10.0.0.0/8,
YON_ADMIN_CIDRS=10.0.0.0/8;deny all
YON_RELEASE=main"
YON_RELEASE=feat/x
YON_RELEASE=V1
YON_VM=yon_acme|
BAD
ok "... none wrote a bootstrap script or applied anything" [ ! -e "$H/bad/bootstrap.sh" -a ! -s "$H/log" ]
ok "the same settings without a bad one are accepted" grep -q bootstrap.sh <(up bad || true)
rm "$H/bad/repo"
ok "refused: no repo, naming the template to start one from" grep -q '^server: .*YON_REPO_URL.*docs/business-template' <(up bad)

# app-clients.sh: a service that runs at both sites registers only this site's
# host, and one that runs only elsewhere no client at all. The services come from
# the business's repo as pushed, YON's UI from this checkout.
mkdir -p "$H/repo/platforms/acme/services"/{both/local,both/office,away/local}
for v in both away; do
  printf 'service: { name: %s, auth: true }\n' $v > "$H/repo/platforms/acme/services/$v/service.yaml"
  for d in "$H/repo/platforms/acme/services/$v"/*/; do
    printf 'service: { endpoints: { internal: { hosts: [%s-%s.acme.example] } } }\n' $v "$(basename "$d")" > "$d/values.yaml"
  done
done
git -C "$H/repo" init -q -b main; git -C "$H/repo" add .
git -C "$H/repo" -c user.name=t -c user.email=t@t commit -qm init
CLIENTS=1 PATH="$H/bin:$PATH" YON_HOME=$H/onprem YON_REPO_URL=$H/repo bash scripts/app-clients.sh < /dev/null > "$H/out" 2>&1 || true
check "app-clients.sh on a server: the business repo's services at this site, and yon-ui, own hosts only" \
  '[.[] | select(.clientId?) | .redirectUris] == [["https://both-office.acme.example/*"], ["https://yon.acme.example/*"]]' "$(jq -sc . "$H/clients")"

ok "... and says so when it can't read that repo" grep -q "^server: can't read main of $H/none" \
  <(PATH="$H/bin:$PATH" YON_HOME=$H/onprem YON_REPO_URL=$H/none bash scripts/app-clients.sh < /dev/null 2>&1)

check "oidc:yon-admins is cluster-admin (addons/oidc-rbac.yaml, synced by the server root)" \
  '.kind == "ClusterRoleBinding" and .roleRef.name == "cluster-admin" and .subjects == [{"kind": "Group", "name": "oidc:yon-admins", "apiGroup": "rbac.authorization.k8s.io"}]' "$(yq . addons/oidc-rbac.yaml)"
check "the server root syncs addons/oidc-rbac.yaml" '.spec.source.directory.exclude | test("oidc-rbac") | not' "$ROOT"
# server: users and groups only added (TOTP survives), clients overwritten (realm edits land)
for re in 'defaultAction=true' 'registrationAllowed=false' '{ifResourceExists: "SKIP", users, groups}' '{ifResourceExists: "OVERWRITE", clients}'; do
  if grep -qF "$re" scripts/app-clients.sh; then echo "ok   app-clients.sh on a server: $re"; else echo "FAIL app-clients.sh on a server: $re"; FAILED=1; fi
done
check "registry: yon-registry on the ClusterIP the bootstrap's registries.yaml mirrors to" \
  ".[] | select(.kind == \"Service\" and .metadata.name == \"yon-registry\") | .metadata.namespace == \"yon-system\" and (\"http://\" + .spec.clusterIP + \":5000\") == $(yq -c '.mirrors["localhost:5001"].endpoint[0]' <<<"$REGISTRIES")"

# The build path: pulls need no login, so that port can't write; pushes need buildkitd's certificate
check "registry: the node's port is read-only, the push port takes certificates only" \
  '.[] | select(.kind == "ConfigMap" and .metadata.name == "registry") | .data | (."read.yml" | test("readonly: \\{ enabled: true \\}") and test(":5000")) and (."push.yml" | test("clientcas: ") and test(":5001"))'
check "registry: the read process mounts the store read-only" \
  '.[] | select(.kind == "Deployment" and .metadata.name == "registry") | .spec.template.spec.containers[] | select(.args == ["/etc/registry/read.yml"]) | .volumeMounts[] | select(.name == "data") | .readOnly == true'
check "registry: its disk syncs with it, not before (local-path binds on first use: a deadlock)" \
  'map(select(.metadata.name == "registry" and (.kind | IN("Deployment", "PersistentVolumeClaim"))) | .metadata.annotations["argocd.argoproj.io/sync-wave"]) | length == 2 and (unique | length == 1)'
check "registry: only buildkitd reaches the push port" \
  '.[] | select(.kind == "NetworkPolicy" and .metadata.name == "registry") | [.spec.ingress[] | select(any(.ports[]; .port == 5001)) | .from] == [[{"podSelector":{"matchLabels":{"app":"buildkitd"}}}]]'
check "builds reach DNS, the registry and public web ports, nothing private" \
  '.[] | select(.kind == "NetworkPolicy" and .metadata.name == "buildkitd-egress") | .spec.policyTypes == ["Egress"] and ([.spec.egress[].to[] | select(.ipBlock) | .ipBlock] == [{"cidr":"0.0.0.0/0","except":["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","100.64.0.0/10","169.254.0.0/16"]}]) and ([.spec.egress[] | select(any(.to[]; .ipBlock)) | .ports[].port] == [80,443])'
check "the root leaves buildkitd to the overlay" '.spec.source.directory.exclude | test("yon-system/buildkit.yaml")' "$ROOT"

# Backups from $YON_HOME files
for re in 'for NS in platform-db yon-system' 'create secret generic yon-backup-s3 --from-file="$BACKUP"' 'WARNING: backups are OFF'; do
  if grep -qF -- "$re" scripts/kind-up.sh; then echo "ok   kind-up on a server: $re"; else echo "FAIL kind-up on a server: $re"; FAILED=1; fi
done

# Hardening, enforced: a project or platform service asking for every host
# grant gets none, Pod Security restricted and default-deny egress. Rendered
# with ArgoCD's precedence: valueFiles < valuesObject < parameters.
TMP=$H/render; mkdir "$TMP"
cat > "$TMP/project.yaml" <<YAML
project:
  name: shop
  privileged: true
  hostPaths: [/etc]
  hostPorts: ["22"]
  restrictEgress: false
  volumes:
    data: { path: /root }
argoProject: false
sourceRepos: [a, b, https://evil.example/x.git]
YAML
cat > "$TMP/service.yaml" <<YAML
service:
  name: web
  privileged: true
  hostPaths: [/etc]
  hostPorts: ["22"]
  hosts: [grafana.acme.example]
  ports: [{ name: http, port: 8080 }]
  deployment: { containers: { app: { image: { ref: localhost:5001/web:1 } } } }
YAML
render() { # appset chart values-file
  local helm sets=()
  helm=$(jq -c --arg n "$1" '.[] | select(.kind == "ApplicationSet" and .metadata.name == $n) | .spec.template.spec.sources[0].helm' <<<"$RENDER")
  jq '.valuesObject' <<<"$helm" > "$TMP/vo.json"
  while read -r kv; do sets+=(--set "$kv"); done < <(jq -r '.parameters[] | "\(.name)=\(.value | sub("\\{\\{.*\\}\\}"; "shop"))"' <<<"$helm")
  helm template x "charts/$2" -f "$3" -f "$TMP/vo.json" "${sets[@]}" | yq -s -c '[.[] | select(. != null)]'
}
for r in "projects yon-project $TMP/project.yaml" "services yon-service $TMP/service.yaml"; do
  set -- $r
  OUT=$(render "$@") || { echo "FAIL $1 renders"; FAILED=1; continue; }
  check "$1: namespace enforces Pod Security restricted" \
    '.[] | select(.kind == "Namespace") | .metadata.labels["pod-security.kubernetes.io/enforce"] == "restricted"'
  check "$1: empty guard grants (no privileged, host paths, ports or, for a service, hostnames)" \
    '.[] | select(.kind == "Namespace") | (.metadata.labels["yon.dev/privileged"] // null) == null and ((.metadata.annotations // {}) | keys | map(select(startswith("yon.dev/"))) == [])'
done
# Pod Security restricted, per container: a plain yon add service (no
# securityContext of its own) with a sidecar and a job passes on a server, in a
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
# An image that starts as root: only mapped to an ordinary user, and only where the project says so
sed 's/^  name: app$/&\n  rootImage: true/; /runAsUser/d' "$TMP/app.yaml" > "$TMP/root.yaml"
OUT=$(render project-services yon-service "$TMP/root.yaml")
check "rootImage: every pod gets its own user namespace, no escalation, and may be root" \
  '[.[] | (.spec.template.spec // .spec.jobTemplate.spec.template.spec // empty) | .hostUsers == false and .securityContext == {"seccompProfile": {"type": "RuntimeDefault"}} and ([(.containers + (.initContainers // []))[].securityContext] | all(. == {"allowPrivilegeEscalation": false}))] | length == 2 and all'
OUT=$(render services yon-service "$TMP/root.yaml")
ROOTNS='.[] | select(.kind == "Namespace") | .metadata.labels | [.["pod-security.kubernetes.io/enforce"], .["yon.dev/root-images"]]'
check "rootImage: a platform service's own namespace is baseline, under the root-images rule" "$ROOTNS == [\"baseline\", \"true\"]"
sed 's/^  name: shop$/&\n  rootImages: true/' "$TMP/project.yaml" > "$TMP/rootproject.yaml"
OUT=$(render projects yon-project "$TMP/rootproject.yaml")
check "rootImages: the project's namespace is baseline, under the root-images rule" "$ROOTNS == [\"baseline\", \"true\"]"
OUT=$(yq -s -c . clusters/server/addons/root-images.yaml)
check "root-images rule: denies, fails closed, and covers namespaces with that label" \
  '(.[0].spec.failurePolicy == "Fail") and .[1].spec.validationActions == ["Deny"] and .[1].spec.matchResources.namespaceSelector.matchExpressions == [{"key": "yon.dev/root-images", "operator": "Exists"}]'
OUT=$(helm template x charts/yon-service -f "$TMP/root.yaml" | yq -s -c '[.[] | select(. != null)]')
check "rootImage changes nothing on Kind and the homelab" '[.. | objects | select(has("hostUsers"))] == []'
OUT=$(helm template x charts/yon-service -f "$TMP/app.yaml" | yq -s -c '[.[] | select(. != null)]')
check "Kind and the homelab (podSecurity unset) get only the service's own securityContext" \
  '[.. | objects | select(has("image") and has("securityContext"))] == [] and ([.[] | (.spec.template.spec // .spec.jobTemplate.spec.template.spec // empty) | .securityContext] == [{"runAsUser": 1000}, {"runAsUser": 1000}])'

OUT=$(render projects yon-project "$TMP/project.yaml")
check "projects: the platform's oidc: groups get RoleBindings" \
  '[.[] | select(.kind == "RoleBinding") | .subjects[].name] | (index("oidc:acme-admin") != null) and (index("oidc:acme-member") != null) and (index("oidc:acme-viewer") != null)'
check "projects: restricted egress still reaches the server's own ingress (a private address on-prem)" \
  '[.[] | select(.kind == "NetworkPolicy" and .metadata.name == "restrict-egress") | .spec.egress[] | select(.to == [{"ipBlock": {"cidr": "192.168.1.10/32"}}]) | .ports[].port] | index(443) != null'
check "projects: default-deny egress" '[.[] | select(.kind == "NetworkPolicy") | .metadata.name] | index("restrict-egress") != null'
check "projects: the AppProject reads the two repos only, into its own namespace, whatever project.yaml says" \
  "[.[] | select(.kind == \"AppProject\") | .spec | [.sourceRepos, [.destinations[].namespace]]] == [[[\"$YON_URL\", \"$APPS_REPO\"], [\"shop\"]]]"
check "projects: a volume that names a host dir gets a new disk instead" \
  '([.[] | select(.kind == "PersistentVolume")] == []) and ([.[] | select(.kind == "PersistentVolumeClaim") | [.metadata.name, .spec.volumeName, .spec.storageClassName]] == [["data", null, null]])'
# Kind's and the homelab's renders keep no label (the chart default is empty)
check "charts default to no Pod Security label" '.podSecurity == ""' "$(yq . charts/yon-project/values.yaml)"
check "service chart defaults to no Pod Security label" '.podSecurity == ""' "$(yq . charts/yon-service/values.yaml)"

exit $FAILED
