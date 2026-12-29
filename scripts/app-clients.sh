#!/usr/bin/env bash
set -euo pipefail
# Keycloak clients for auth: true services, and their OIDC_CLIENT_SECRET in
# yon-secrets (the chart's ExternalSecret syncs it). Keycloak keeps them in
# Postgres; kind-up reruns this every yon up so a fresh DB gets them back, and
# yon add --auth runs it for the new service.
#   app-clients.sh                  realm.yaml over the live realm, then every
#                                   auth service in platforms/
#   app-clients.sh <service-dir>... just these clients
cd "$(dirname "$0")/.."

YON_HOME=${YON_HOME:-$HOME/.config/yon}
# Not keycloak.env: that feeds keycloak-secrets, which has Reloader, so a new
# key would restart Keycloak and wipe the clients this just made.
SECRETS=$YON_HOME/app-clients.env
# Same target file the CLI reads (internal.Context): k3s, server or Kind.
case "$(cat "$YON_HOME/target" 2>/dev/null || true)" in
  k3s) CONTEXT=k3s ;;
  server) CONTEXT=server ;;
  *) CONTEXT=kind-yon ;;
esac
# server: hosts are <name>.<domain>, and only the business's platform syncs,
# from its site's folders (kind-up.sh exports all three)
DOMAIN=${YON_DOMAIN:-$(cat "$YON_HOME/domain" 2>/dev/null || true)}
PLATFORM=${YON_PLATFORM:-$(cat "$YON_HOME/platform" 2>/dev/null || true)}
SITE=${YON_SITE:-$(cat "$YON_HOME/site" 2>/dev/null || echo local)}
KC=(kubectl --context "$CONTEXT")
# k3s: its platforms and realm live in their own repo (kind-up.sh, YON_HOMELAB)
if [ "$CONTEXT" = k3s ]; then cd "${YON_HOMELAB:-$(cat "$YON_HOME/homelab")}"; fi
# server: its platform is in the business's repo, read as ArgoCD does: main, as pushed.
# The YON UI's service.yaml stays this checkout's.
YON=$PWD
if [ "$CONTEXT" = server ]; then
  APPS=$(mktemp -d); trap 'rm -rf "$APPS"' EXIT
  CRED=()
  # Through a git helper, so the token stays out of argv and the clone's config
  [ ! -s "$YON_HOME/repo-token" ] ||
    CRED=(-c credential.helper= -c 'credential.helper=!f() { echo username=yon; echo "password=$(cat "$YON_HOME/repo-token")"; }; f')
  REPO=${YON_REPO_URL:-$(cat "$YON_HOME/repo")}
  YON_HOME=$YON_HOME git "${CRED[@]}" clone -q --depth 1 -b main -- "$REPO" "$APPS" ||
    { echo "server: can't read main of $REPO ($YON_HOME/repo; a private one needs a read-only token in $YON_HOME/repo-token)" >&2; exit 1; }
  cd "$APPS"
fi

client_json() { # id secret hosts -> Keycloak client representation
  jq -n --arg id "$1" --arg secret "$2" --arg hosts "$3" '
    ($hosts | split("\n") | map(select(. != "") | "https://" + .)) as $urls | {
      clientId: $id, enabled: true, publicClient: false, secret: $secret,
      standardFlowEnabled: true, directAccessGrantsEnabled: false, serviceAccountsEnabled: false,
      redirectUris: ($urls | map(. + "/*")), webOrigins: $urls,
      protocolMappers: [{
        name: "groups", protocol: "openid-connect", protocolMapper: "oidc-group-membership-mapper",
        config: {"claim.name": "groups", "full.path": "false", "id.token.claim": "true",
                 "access.token.claim": "true", "userinfo.token.claim": "true"}}]}'
}

kcadm() { # script [args...]: sh in the Keycloak pod with kc() logged in; stdin passes through
  # kcadm runs in the pod: plain http to itself, and the admin password never leaves the cluster
  "${KC[@]}" -n keycloak exec -i deploy/keycloak -- sh -c '
    kc() { /opt/keycloak/bin/kcadm.sh "$@" --config /tmp/kcadm.config; }
    # Retried: yon-pg restarts once when server backups turn on, and Keycloak fails logins meanwhile
    for i in $(seq 30); do
      kc config credentials --server http://localhost:8080 --realm master \
        --user "$KC_BOOTSTRAP_ADMIN_USERNAME" --password "$KC_BOOTSTRAP_ADMIN_PASSWORD" >/dev/null 2>&1 && break
      sleep 5
    done
    '"$1" sh "${@:2}"
}

realm_import() { # partialImport JSON on stdin
  if [ "$CONTEXT" != server ]; then kcadm 'kc create partialImport -r yon -f - >/dev/null'; return; fi
  # server: users are real and enrol TOTP, so an OVERWRITE (which re-creates
  # them) would wipe their second factor and password every yon up: users and
  # groups (names only, and overwriting one drops its members) are SKIP, so only
  # missing ones land. Clients hold no user state: OVERWRITE, so realm.jsonnet
  # edits reach the live realm (their sessions end, as on Kind and k3s).
  # shortcut: an edit to an existing user (email, groups) doesn't reach a server's
  # realm; change it in the console.
  local p; p=$(cat)
  jq '{ifResourceExists: "SKIP", users, groups}' <<<"$p" | kcadm 'kc create partialImport -r yon -f - >/dev/null'
  jq '{ifResourceExists: "OVERWRITE", clients}' <<<"$p" | kcadm 'kc create partialImport -r yon -f - >/dev/null'
}

realm_sync() { # realm.yaml's users, groups and clients over the live realm
  # --import-realm skips a realm that's already in Postgres, so edits and
  # keycloak.env rotations land here. OVERWRITE re-creates each one (their
  # sessions end); app clients aren't in realm.yaml and stay. The ConfigMap is
  # what ArgoCD synced; ${VAR}s come from keycloak.env, values on stdin, out of ps.
  # Groups need a path or Keycloak misses the existing one and hits "Duplicate
  # resource"; users go in the same call, since overwriting a group drops its members.
  "${KC[@]}" -n keycloak get cm keycloak-realm -o jsonpath='{.data.yon-realm\.json}' |
    (set -a; . "$YON_HOME/keycloak.env"
     jq --arg ctx "$CONTEXT" '{ifResourceExists: "OVERWRITE", users, groups: [.groups[] | .path = "/" + .name], clients} |
       # k3s is real: no password grant, no alice/bob fixtures (the Kind kuttl suites need both)
       if $ctx == "k3s" then .users |= map(select(.username | IN("alice", "bob") | not))
         | .clients |= map(.directAccessGrantsEnabled = false) else . end |
       walk(if type == "string" then gsub("\\$\\{(?<v>[A-Z_]+)\\}"; $ENV[.v]) else . end)') |
    realm_import
  # server: realm settings aren't in a partial import, so they're enforced here
  if [ "$CONTEXT" = server ]; then
    kcadm 'kc update realms/yon -s registrationAllowed=false -s bruteForceProtected=true
      kc update authentication/required-actions/CONFIGURE_TOTP -r yon -s enabled=true -s defaultAction=true'
  fi
  echo "keycloak realm yon synced from realm.yaml"
}

client() { # service-dir
  local dir=${1%/} id var secret hosts vals cvar cookie
  id=$(yq -r '.service.name' "$dir/service.yaml")
  # Realm clients are global: project services get the chart's yon.id prefix
  if [[ $dir == platforms/*/projects/*/services/* ]]; then id=$(cut -d/ -f4 <<<"$dir")-$id; fi
  case $id in kubernetes|argocd|grafana) echo "skipping $dir: $id is a platform client" >&2; return ;; esac

  # Kept across yon down/up, so a recreated client keeps its secret
  var=$(tr a-z- A-Z_ <<<"$id")_CLIENT_SECRET
  grep -q "^$var=" "$SECRETS" 2>/dev/null ||
    (umask 077; echo "$var=$(openssl rand -hex 24)" >> "$SECRETS")
  secret=$(sed -n "s/^$var=//p" "$SECRETS")

  # oauth2-proxy services (yon-ui) list a cookie secret too.
  # Kept like the client secret: a new one each run logs everyone out.
  cookie=
  if yq -e '.service.secrets | index("OAUTH2_PROXY_COOKIE_SECRET") != null' "$dir/service.yaml" >/dev/null 2>&1; then
    cvar=$(tr a-z- A-Z_ <<<"$id")_COOKIE_SECRET
    grep -q "^$cvar=" "$SECRETS" 2>/dev/null ||
      (umask 077; echo "$cvar=$(openssl rand -hex 16)" >> "$SECRETS")
    cookie=$(sed -n "s/^$cvar=//p" "$SECRETS")
  fi

  # Merge patch, not apply: yon add client-side applies the app's own keys
  # here, and a server-side apply takes those fields over and drops them.
  # Values on stdin, out of ps.
  "${KC[@]}" -n yon-secrets get secret "$id-secrets" >/dev/null 2>&1 ||
    "${KC[@]}" -n yon-secrets create secret generic "$id-secrets" >/dev/null
  jq -nc --arg s "$secret" --arg c "$cookie" \
    '{stringData: ({OIDC_CLIENT_SECRET: $s} + (if $c == "" then {} else {OAUTH2_PROXY_COOKIE_SECRET: $c} end))}' |
    "${KC[@]}" -n yon-secrets patch secret "$id-secrets" --type merge --patch-file /dev/stdin >/dev/null
  # A failed ExternalSecret waits up to 5 min before it looks again: any change to it is a retry now
  "${KC[@]}" annotate externalsecret -A --field-selector "metadata.name=$id-secrets" \
    "yon.dev/synced-at=$(date +%s)" --overwrite >/dev/null 2>&1 || true

  # Ingress hosts: drop Kind's :8080 (the browser comes in on 443)
  vals=("$dir"/*/values.yaml)
  # Per-cluster values (yon-ui): each cluster registers only its own hosts,
  # so neither Keycloak redirects a login to the other cluster's UI.
  if [ -f "$dir/k3s/values.yaml" ]; then
    [ "$CONTEXT" = k3s ] && vals=("$dir/k3s/values.yaml") || vals=("$dir/local/values.yaml")
  fi
  # A server registers only its own site's hosts (yon-ui, YON's own, has just local/)
  if [ "$CONTEXT" = server ] && [[ $dir == platforms/* ]]; then vals=("$dir/$SITE/values.yaml"); fi
  hosts=$(yq -r '.service.endpoints.internal.hosts[]?' "${vals[@]}" | sed 's/:8080$//')
  if [ "$CONTEXT" = server ]; then hosts=$(sed "s/yon\.localhost\$/$DOMAIN/" <<<"$hosts"); fi
  client_json "$id" "$secret" "$hosts" | kcadm '
    uuid=$(kc get clients -r yon -q clientId="$1" --fields id --format csv --noquotes)
    if [ -n "$uuid" ]; then kc update "clients/$uuid" -r yon -f -; else kc create clients -r yon -f - >/dev/null; fi
  ' "$id"
  echo "keycloak client $id"
}

SYNC=
if [ $# -eq 0 ]; then
  SYNC=1
  # addons/yon-system/*: yon-ui, on both clusters
  globs=(platforms/*/services/*/service.yaml platforms/*/projects/*/services/*/service.yaml addons/yon-system/*/service.yaml)
  # server: the business's platform and the YON UI (clusters/server/addons), nothing else
  [ "$CONTEXT" != server ] || globs=("platforms/$PLATFORM"/services/*/service.yaml "platforms/$PLATFORM"/projects/*/services/*/service.yaml "$YON/addons/yon-system/yon-ui/service.yaml")
  for f in "${globs[@]}"; do
    # Not at this site: no app, so no client
    if [ "$CONTEXT" = server ] && [[ $f == platforms/* ]] && [ ! -f "$(dirname "$f")/$SITE/values.yaml" ]; then continue; fi
    if [ -f "$f" ] && [ "$(yq -r '.service.auth' "$f")" = true ]; then set -- "$@" "$(dirname "$f")"; fi
  done
fi

# Fresh yon up: ArgoCD syncs Keycloak minutes after kind-up applies the root app
echo "waiting for keycloak (app clients)..."
for _ in $(seq 120); do
  "${KC[@]}" -n keycloak get deploy keycloak >/dev/null 2>&1 && break
  sleep 5
done
"${KC[@]}" -n keycloak rollout status deploy/keycloak --timeout=10m >/dev/null

[ -z "$SYNC" ] || realm_sync
for dir in "$@"; do client "$dir"; done
