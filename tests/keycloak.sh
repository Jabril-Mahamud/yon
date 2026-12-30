#!/usr/bin/env bash
set -euo pipefail
# Static checks for Keycloak (addons/keycloak): realm groups, users, clients and
# the groups claim, and no secrets in git. Needs yq (jq wrapper) and jq.
cd "$(dirname "$0")/.."

DIR=addons/keycloak
FAILED=0
check() { # description jq-expr json
  if echo "$3" | jq -e "$2" >/dev/null 2>&1; then echo "ok   $1"; else echo "FAIL $1"; FAILED=1; fi
}

DOCS=$(awk 'FNR == 1 { print "---" } 1' "$DIR"/*.yaml 2>/dev/null | yq -s . 2>/dev/null || echo '[]')
REALM=$(echo "$DOCS" | jq -r '.[] | select(.kind == "ConfigMap" and .metadata.name == "keycloak-realm") | .data["yon-realm.json"]' 2>/dev/null || true)
[ -n "$REALM" ] || REALM='{}'

check "realm yon, enabled" '.realm == "yon" and .enabled == true' "$REALM"
check "groups: yon-admins and one per sandbox project" '[.groups[].name | select(test("^(yon-admins|team-)"))] | sort == ["team-alpha","team-beta","yon-admins"]' "$REALM"
# Flat names: the groups mapper sends short names (full.path false), so subgroups
# of a platform group would all arrive as "admin"
check "yon's own platform has flat -admin, -member, -viewer groups; other platforms' belong to their install" \
  '[.groups[].name | select(test("-(admin|member|viewer)$"))] | sort == ["yon-admin","yon-member","yon-viewer"]' "$REALM"
check "owner is a yon-admin" '.users[] | select(.username == "owner") | .groups == ["/yon-admins"]' "$REALM"
check "alice in team-alpha, bob in team-beta" \
  '([.users[] | select(.username == "alice") | .groups] == [["/team-alpha"]]) and ([.users[] | select(.username == "bob") | .groups] == [["/team-beta"]])' "$REALM"
# yon up overwrites the realm's users (app-clients.sh), and Kind starts from a
# fresh DB: without fixed ids each user gets a new `sub`, and Grafana's link to
# the user breaks ("unable to create user").
check "users have fixed ids, so sub survives a re-import" \
  '[.users[].id | select(test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"))] | length == 3' "$REALM"
check "users have verified emails (username claim)" 'all(.users[]; .emailVerified == true and (.email | endswith("@yon.localhost")))' "$REALM"
check "clients: kubernetes, argocd, grafana" '[.clients[].clientId] | sort == ["argocd","grafana","kubernetes"]' "$REALM"
check "every client puts groups in its tokens (short names, not paths)" \
  'all(.clients[]; any(.protocolMappers[]; .protocolMapper == "oidc-group-membership-mapper" and .config["claim.name"] == "groups" and .config["full.path"] == "false" and .config["id.token.claim"] == "true"))' "$REALM"
check "kubernetes is public (kubelogin), redirects to localhost" \
  '.clients[] | select(.clientId == "kubernetes") | .publicClient == true and (.redirectUris | any(startswith("http://localhost:8000")))' "$REALM"
check "argocd and grafana are confidential with placeholder secrets" \
  '[.clients[] | select(.clientId != "kubernetes") | .publicClient == false and (.secret | test("^\\$\\{[A-Z_]+\\}$"))] == [true,true]' "$REALM"
check "no literal passwords: every credential is an env placeholder" \
  'all(.users[].credentials[]; .value | test("^\\$\\{[A-Z_]+\\}$"))' "$REALM"

check "Keycloak image pinned, imports the realm on start" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0] | (.image | test("^quay.io/keycloak/keycloak:[0-9]")) and (.args | index("--import-realm") != null)' "$DOCS"
# No fixed hostname: the issuer is the host the request came in on. The host
# (kubectl, ArgoCD, Grafana) keeps https://keycloak.yon.localhost; phones and LAN
# devices can't resolve *.localhost, so their logins (yon.home)
# go through https://keycloak.home (clusters/k3s/addons/keycloak-home.yaml).
# ingress-nginx overwrites X-Forwarded-Host (no use-forwarded-headers), and only
# routes the names it has an Ingress for.
check "no fixed hostname: the issuer follows the request's host (keycloak.yon.localhost or keycloak.home)" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].env | (any(.name == "KC_HOSTNAME") | not) and any(.name == "KC_HOSTNAME_STRICT" and .value == "false")' "$DOCS"
check "secrets come from keycloak-secrets (made by kind-up)" \
  '.[] | select(.kind == "Deployment") | .spec.template.spec.containers[0].envFrom == [{"secretRef":{"name":"keycloak-secrets"}}]' "$DOCS"
check "Ingress serves keycloak.yon.localhost over TLS from yon-ca" \
  '.[] | select(.kind == "Ingress") | .metadata.annotations["cert-manager.io/cluster-issuer"] == "yon-ca" and .spec.tls[0].hosts == ["keycloak.yon.localhost"]' "$DOCS"
# k3s swaps in its own copy with a source allowlist (clusters/k3s/addons/keycloak.yaml):
# its root can only exclude whole files, so the Ingress sits alone in one.
ING=$(yq -s . "$DIR/ingress.yaml" 2>/dev/null || echo '[]')
check "the Ingress has a file of its own (ingress.yaml), nothing else in it" \
  '[.[] | .kind] == ["Ingress"]' "$ING"
check "Kind's Ingress: no allowlist (Kind's https is loopback-only)" \
  '.[0].metadata.annotations["nginx.ingress.kubernetes.io/whitelist-source-range"] == null' "$ING"
# The claim needs yon-pg (wave 5) and yon-shared-pg (6); Keycloak waits on
# its secret, so an earlier wave would block the root before Postgres exists.
check "all at wave 7 (after yon-pg and its ProviderConfig)" '[.[] | .metadata.annotations["argocd.argoproj.io/sync-wave"]] | unique == ["7"]' "$DOCS"

# Postgres, not H2 on the HDD: the H2 file DB timed out /auth under disk
# pressure (2026-11-10), and the realm's live state (app clients) died with the pod.
KCD='.[] | select(.kind == "Deployment") | .spec.template.spec'
check "YonPostgres claim keycloak in keycloak, secret keycloak-db" \
  '.[] | select(.kind == "YonPostgres") | .apiVersion == "yon.dev/v1alpha1" and .metadata.namespace == "keycloak" and .spec.databaseName == "keycloak" and .spec.writeConnectionSecretToRef.name == "keycloak-db"' "$DOCS"
check "Keycloak on Postgres, database keycloak" \
  "$KCD.containers[0].env | any(.name == \"KC_DB\" and .value == \"postgres\") and any(.name == \"KC_DB_URL_DATABASE\" and .value == \"keycloak\")" "$DOCS"
check "DB host, port, user and password from the claim's secret" \
  "[$KCD.containers[0].env[] | select(.valueFrom.secretKeyRef.name == \"keycloak-db\") | {(.name): .valueFrom.secretKeyRef.key}] | add == {\"KC_DB_URL_HOST\":\"endpoint\",\"KC_DB_URL_PORT\":\"port\",\"KC_DB_USERNAME\":\"username\",\"KC_DB_PASSWORD\":\"password\"}" "$DOCS"
check "no H2 volume left" "$KCD | (.volumes | all(.name != \"data\")) and (.containers[0].volumeMounts | all(.mountPath | test(\"h2\") | not))" "$DOCS"
# Prod mode with the settings dev mode used to imply; one replica, local caches.
check "prod mode (start), not start-dev" "$KCD.containers[0].args[0] == \"start\"" "$DOCS"
check "prod mode keeps http behind the ingress, local caches" \
  "$KCD.containers[0].env | any(.name == \"KC_HTTP_ENABLED\" and .value == \"true\") and any(.name == \"KC_PROXY_HEADERS\" and .value == \"xforwarded\") and any(.name == \"KC_CACHE\" and .value == \"local\")" "$DOCS"

if grep -qE 'YON_HOME/keycloak\.env' scripts/kind-up.sh && grep -q 'create secret generic keycloak-secrets' scripts/kind-up.sh; then
  echo "ok   kind-up generates keycloak.env once and loads keycloak-secrets"
else
  echo "FAIL kind-up generates keycloak.env once and loads keycloak-secrets"; FAILED=1
fi

# App clients (auth: true services) are created live by scripts/app-clients.sh,
# not the realm: services come and go, the realm is static.
grep_check() { # description pattern file
  if grep -qE -- "$2" "$3" 2>/dev/null; then echo "ok   $1"; else echo "FAIL $1"; FAILED=1; fi
}
APP=scripts/app-clients.sh
grep_check "kind-up runs app-clients.sh every yon up (realm sync + app clients)" '^scripts/app-clients\.sh$' scripts/kind-up.sh
# --import-realm skips an existing realm, and the realm now persists: yon up
# overwrites realm.yaml's users, groups and clients from the synced ConfigMap,
# ${VAR}s filled from keycloak.env on the host (secrets via stdin, not argv).
# A server's realm adds missing users and groups (TOTP-enrolled users) and overwrites clients, tests/server-profile.sh
grep_check "app clients: full run overwrites realm.yaml's users, groups (with paths), clients" 'ifResourceExists: "OVERWRITE", users, groups: .*\.path = "/" \+ \.name.*, clients' "$APP"
grep_check "app clients: realm sync reads the synced ConfigMap" 'get cm keycloak-realm' "$APP"
grep_check "app clients: realm sync fills \${VAR}s from keycloak.env" 'YON_HOME/keycloak\.env' "$APP"
grep_check "app clients: realm sync via kcadm partialImport" 'create partialImport -r yon' "$APP"
grep_check "app clients: k3s realm sync drops the password grant" '\.clients \|= map\(\.directAccessGrantsEnabled = false\)' "$APP"
grep_check "app clients: k3s realm sync drops the alice/bob fixtures" 'IN\("alice", "bob"\) \| not' "$APP"
grep_check "app clients: no password grant (platform-only)" 'directAccessGrantsEnabled: false' "$APP"
grep_check "app clients: no client credentials flow" 'serviceAccountsEnabled: false' "$APP"
grep_check "app clients: confidential" 'publicClient: false' "$APP"
grep_check "app clients get the groups claim mapper" 'oidc-group-membership-mapper' "$APP"
# keycloak-secrets has Reloader: app secrets in keycloak.env would restart Keycloak for nothing
grep_check "app client secrets kept outside keycloak.env" 'YON_HOME/app-clients\.env' "$APP"
# A server-side apply takes over yon add's client-side keys and drops them
grep_check "OIDC_CLIENT_SECRET merge-patched, so app keys from yon add survive" 'patch secret "\$id-secrets" --type merge' "$APP"
# yon-ui runs on both clusters (UI 6): its client is registered on both, and
# each registers only its own hosts (k3s/values.yaml vs local/), so neither
# Keycloak accepts a redirect to the other cluster's UI.
if grep -qE 'kind-yon \] && UI=' "$APP"; then echo "FAIL app clients: yon-ui registered on k3s too"; FAILED=1
else echo "ok   app clients: yon-ui registered on k3s too"; fi
grep_check "app clients: k3s reads only k3s/values.yaml, Kind skips it" 'CONTEXT" = k3s \] && vals=\("\$dir/k3s/values\.yaml"\)' "$APP"
# oauth2-proxy services (yon-ui) list OAUTH2_PROXY_COOKIE_SECRET:
# app-clients.sh keeps one per client in app-clients.env (a new one each run logs
# everyone out) and merge-patches it beside OIDC_CLIENT_SECRET, so `app-clients.sh <dir>`
# is all a new proxied service needs
grep_check "app clients: cookie secret for services listing OAUTH2_PROXY_COOKIE_SECRET" 'index\("OAUTH2_PROXY_COOKIE_SECRET"\)' "$APP"
grep_check "app clients: cookie secret kept per client in app-clients.env" '_COOKIE_SECRET' "$APP"
if grep -q 'YON_UI_COOKIE_SECRET' scripts/kind-up.sh; then echo "FAIL kind-up leaves cookie secrets to app-clients.sh"; FAILED=1
else echo "ok   kind-up leaves cookie secrets to app-clients.sh"; fi
if bash -n "$APP" 2>/dev/null; then echo "ok   app-clients.sh parses"; else echo "FAIL app-clients.sh parses"; FAILED=1; fi

exit $FAILED
