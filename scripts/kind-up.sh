#!/usr/bin/env bash
set -euo pipefail
# Bring up YON on the host's k3s, a cloud VM's k3s, or the Kind sandbox
# ($YON_HOME/target, written by yon up --target). Safe to re-run.
# Tear down: yon down (Kind only; k3s is systemctl's)
cd "$(dirname "$0")/.."
# Every temp file, from the first: K3S_KCFG is a cluster-admin kubeconfig, and
# an early exit used to leave it in /tmp.
trap 'rm -f "${K3S_KCFG:-}" "${MERGED:-}" "${CFG:-}" "${OIDC:-}"' EXIT

CLUSTER=yon KIND_CONFIG=kind.yaml
ARGOCD_VERSION=10.20.14
REGISTRY=yon-registry
# Outside the repo so it survives yon down and fresh clones: auth config now, CA next.
YON_HOME=${YON_HOME:-$HOME/.config/yon}
# Same file the CLI reads (internal.Target). Only Steps 4, 5, 8 and 9 differ.
TARGET=$(cat "$YON_HOME/target" 2>/dev/null || echo kind)
# Hosts are <name>.$DOMAIN: Kind's and k3s's yon.localhost, a cloud's own.
DOMAIN=yon.localhost
case "$TARGET" in
  kind) CONTEXT=kind-$CLUSTER ;;
  k3s) CONTEXT=k3s ;;
  cloud) CONTEXT=cloud ;;
  *) echo "unknown target $TARGET in $YON_HOME/target (kind, k3s or cloud)" >&2; exit 1 ;;
esac

# cloud: one business's YON. Its settings come from env, else $YON_HOME files,
# and fill clusters/cloud.yaml's @YON_*@ at Step 8: never in git.
setting() { # ENV_NAME file -> value
  local v=${!1:-}
  [ -n "$v" ] || v=$(cat "$YON_HOME/$2" 2>/dev/null || true)
  printf %s "$v"
}
if [ "$TARGET" = cloud ]; then
  DOMAIN=$(setting YON_DOMAIN domain)
  YON_PLATFORM=$(setting YON_PLATFORM platform)
  YON_ACME_EMAIL=$(setting YON_ACME_EMAIL acme-email)
  # letsencrypt-staging for a first bring-up: untrusted certs, so logins fail until prod
  YON_ACME_ISSUER=$(setting YON_ACME_ISSUER acme-issuer)
  YON_ACME_ISSUER=${YON_ACME_ISSUER:-letsencrypt}
  [[ $DOMAIN =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && $DOMAIN == *.* ]] ||
    { echo "cloud: set YON_DOMAIN (or $YON_HOME/domain) to the domain whose *.<domain> points at the VM, got '$DOMAIN'" >&2; exit 1; }
  [[ $YON_PLATFORM =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] ||
    { echo "cloud: set YON_PLATFORM (or $YON_HOME/platform) to the business's platform name, got '$YON_PLATFORM'" >&2; exit 1; }
  [[ $YON_ACME_EMAIL =~ ^[^[:space:]@|]+@[^[:space:]@|]+\.[^[:space:]@|]+$ ]] ||
    { echo "cloud: set YON_ACME_EMAIL (or $YON_HOME/acme-email): Let's Encrypt's expiry notices go there, got '$YON_ACME_EMAIL'" >&2; exit 1; }
  case $YON_ACME_ISSUER in letsencrypt|letsencrypt-staging) ;;
    *) echo "cloud: YON_ACME_ISSUER is letsencrypt or letsencrypt-staging, got '$YON_ACME_ISSUER'" >&2; exit 1 ;;
  esac
  # Kind's platform and YON's own tenant never double as a business's
  case $YON_PLATFORM in sandbox|yon)
    echo "cloud: YON_PLATFORM=$YON_PLATFORM is reserved: pick the business's own name" >&2; exit 1 ;;
  esac
  export YON_DOMAIN=$DOMAIN YON_PLATFORM # app-clients.sh, Step 10
  # YON never installs on the VM: it writes the user data for any provider's
  # Ubuntu VM (clusters/cloud/cloud-init.yaml filled in), then fetches k3s's
  # kubeconfig over Tailscale SSH as context cloud once the VM is up.
  if ! kubectl config get-contexts cloud >/dev/null 2>&1; then
    YON_VM=$(setting YON_VM vm); YON_VM=${YON_VM:-yon-$YON_PLATFORM}
    KCFG=${KUBECONFIG:-$HOME/.kube/config}; KCFG=${KCFG%%:*}
    # The tailnet IP, once k3s has written its kubeconfig: cloud-init takes a few minutes
    if VM_IP=$(ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "root@$YON_VM" \
         'test -s /etc/rancher/k3s/k3s.yaml && tailscale ip -4' 2>/dev/null); then
      K3S_KCFG=$(mktemp) MERGED=$(mktemp)
      ssh "root@$YON_VM" cat /etc/rancher/k3s/k3s.yaml | yq -y --arg s "https://$VM_IP:6443" '
        .clusters[0].cluster.server = $s | .clusters[0].name = "cloud" | .users[0].name = "cloud"
        | .contexts[0] = {name: "cloud", context: {cluster: "cloud", user: "cloud"}} | del(."current-context")' > "$K3S_KCFG"
      mkdir -p "$(dirname "$KCFG")"
      KUBECONFIG="$K3S_KCFG:$KCFG" kubectl config view --flatten > "$MERGED"
      chmod 600 "$MERGED" && mv "$MERGED" "$KCFG"
      rm -f "$K3S_KCFG"
      echo "cloud: merged $YON_VM's k3s kubeconfig into $KCFG as context cloud ($VM_IP)"
    else
      TS_AUTHKEY=$(setting YON_TS_AUTHKEY tailscale-authkey)
      [[ $TS_AUTHKEY =~ ^tskey-[A-Za-z0-9-]+$ ]] || { cat >&2 <<EOF
cloud: no Tailscale auth key at $YON_HOME/tailscale-authkey. Make a one-off key
(https://login.tailscale.com/admin/settings/keys: not reusable, expires in 1h;
it ends up in the VM's user data) and save it (input hidden, file 600):
  (umask 077; read -rsp 'key: ' T; printf %s "\$T" > $YON_HOME/tailscale-authkey)
EOF
        exit 1; }
      (umask 077; sed -e "s|@YON_DOMAIN@|$DOMAIN|" -e "s|@YON_VM@|$YON_VM|" -e "s|@TS_AUTHKEY@|$TS_AUTHKEY|" \
        clusters/cloud/cloud-init.yaml > "$YON_HOME/cloud-init.yaml")
      cat >&2 <<EOF
cloud: no kubectl context 'cloud', and root@$YON_VM doesn't answer over Tailscale SSH yet.
  1. Create an Ubuntu VM (x86_64 or arm64) with this as its user data (cloud-init):
       $YON_HOME/cloud-init.yaml
     It joins the tailnet as $YON_VM and installs k3s. Delete the file once the VM is up.
  2. Open inbound TCP 80 and 443 on the provider's firewall, nothing else.
  3. Point *.$DOMAIN (A record) at the VM's public IP.
  4. Rerun yon up --target cloud: it fetches the kubeconfig into $KCFG as context cloud.
EOF
      exit 1
    fi
  fi
fi

# k3s: the host's cluster config, addons and platforms live in their own repo,
# which reads this one's charts (docs/business-template's layout).
if [ "$TARGET" = k3s ]; then
  YON_HOMELAB=$(setting YON_HOMELAB homelab)
  [ -f "$YON_HOMELAB/clusters/k3s.yaml" ] ||
    { echo "k3s: set YON_HOMELAB (or $YON_HOME/homelab) to the checkout holding clusters/k3s.yaml, got '$YON_HOMELAB'" >&2; exit 1; }
  export YON_HOMELAB # app-clients.sh
fi

# Kind's yon add pushes to the repo ArgoCD reads, so that must be the user's own.
# Looks at what is pushed, not at this checkout: ArgoCD only sees the former.
# Checked up front so a missed step fails before a cluster gets created.
if [ "$TARGET" = kind ]; then
  REPO_URL=$(scripts/use-fork.sh --url)
  git fetch -q origin main
  PUSHED=$(git show FETCH_HEAD:clusters/kind.yaml | sed -n 's/^ *repoURL: //p')
  if [ "$PUSHED" != "$REPO_URL" ]; then
    cat >&2 <<EOF
origin is $REPO_URL, but its main branch tells ArgoCD to read $PUSHED.
Point it at your fork, then rerun yon up:
  scripts/use-fork.sh
  git commit -am "chore: use my fork"
  git push origin main
EOF
    exit 1
  fi
fi

# Step 1: registry. Outlives the cluster on purpose: images survive yon down/up.
# k3s runs its own on the same 127.0.0.1:5001 (its own repo's registry addon).
if [ "$TARGET" = kind ]; then
  docker inspect "$REGISTRY" >/dev/null 2>&1 ||
    docker run -d --restart=always -p 127.0.0.1:5001:5000 --name "$REGISTRY" registry:2 >/dev/null
  docker start "$REGISTRY" >/dev/null
fi

# Step 2: local CA for TLS (cert-manager's yon-ca issuer) and OIDC (the
# apiserver trusts Keycloak's cert through it). Kept across yon down/up so it
# only has to be trusted once.
if [ ! -f "$YON_HOME/ca/ca.crt" ]; then
  mkdir -p "$YON_HOME/ca" && chmod 700 "$YON_HOME/ca"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -subj "/CN=YON local CA" -keyout "$YON_HOME/ca/ca.key" -out "$YON_HOME/ca/ca.crt" \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign 2>/dev/null
fi

# Step 3: apiserver auth config: kubectl logs in through Keycloak. Rewritten on
# every run and reloaded live by the apiserver (structured auth config), so no
# cluster recreate. Usernames are emails, prefixed oidc: like groups, so a
# Keycloak group can never pose as a system: one.
[ -f "$YON_HOME/ca/ca.crt" ] || { echo "no CA at $YON_HOME/ca/ca.crt" >&2; exit 1; }
mkdir -p "$YON_HOME/auth"
# Write then rename: the apiserver watches the file, and a truncate-then-write
# lets it read an empty config ("empty config data").
cat > "$YON_HOME/auth/config.yaml.tmp" <<EOF
apiVersion: apiserver.config.k8s.io/v1
kind: AuthenticationConfiguration
jwt:
  - issuer:
      url: https://keycloak.$DOMAIN/realms/yon
      audiences: [kubernetes]
      certificateAuthority: |
$(sed 's/^/        /' "$YON_HOME/ca/ca.crt")
    claimMappings:
      username: { claim: email, prefix: "oidc:" }
      groups: { claim: groups, prefix: "oidc:" }
EOF
mv "$YON_HOME/auth/config.yaml.tmp" "$YON_HOME/auth/config.yaml"

say() { printf '  %s\n' "$@" >&2; } # one indented line per arg
# Server-side: client-side apply copies the whole Secret, values included, into its
# last-applied-configuration annotation, which `kubectl describe` prints
apply_secret() { kubectl apply --server-side --force-conflicts -f - >/dev/null; }

# Step 4: cluster
if [ "$TARGET" = k3s ]; then
  # k3s is installed on the host, so YON only checks its config: installing
  # needs root, and YON never runs sudo. Rendered under YON_HOME so the
  # printed install line still points at a file after this exits.
  mkdir -p "$YON_HOME/k3s"
  sed "s|@YON_HOME@|$YON_HOME|" "$YON_HOMELAB/k3s.yaml" > "$YON_HOME/k3s/config.yaml"
  if ! cmp -s "$YON_HOME/k3s/config.yaml" /etc/rancher/k3s/config.yaml ||
     ! cmp -s "$YON_HOMELAB/k3s-registries.yaml" /etc/rancher/k3s/registries.yaml; then
    echo "/etc/rancher/k3s differs from the repo's k3s config. Install it, then rerun yon up:" >&2
    say "sudo install -m 644 -D $YON_HOME/k3s/config.yaml /etc/rancher/k3s/config.yaml" \
      "sudo install -m 644 -D $YON_HOMELAB/k3s-registries.yaml /etc/rancher/k3s/registries.yaml" \
      "sudo systemctl restart k3s"
    exit 1
  fi
  [ -r /etc/rancher/k3s/k3s.yaml ] || { echo "no /etc/rancher/k3s/k3s.yaml: is k3s running?" >&2; exit 1; }
  # Merge k3s's kubeconfig as cluster/user/context k3s (it calls them all
  # default). The new file goes first in KUBECONFIG so its k3s entries replace
  # stale ones; current-context dropped so the merge keeps the user's.
  K3S_KCFG=$(mktemp) MERGED=$(mktemp)
  yq -y '.clusters[0].name = "k3s" | .users[0].name = "k3s" | .contexts[0].name = "k3s"
    | .contexts[0].context.cluster = "k3s" | .contexts[0].context.user = "k3s" | del(."current-context")' \
    /etc/rancher/k3s/k3s.yaml > "$K3S_KCFG"
  mkdir -p "$HOME/.kube"
  KUBECONFIG="$K3S_KCFG:$HOME/.kube/config" kubectl config view --flatten > "$MERGED"
  if [ -f "$HOME/.kube/config" ]; then cp -p "$HOME/.kube/config" "$HOME/.kube/config.bak"; fi
  chmod 600 "$MERGED" && mv "$MERGED" "$HOME/.kube/config"
  rm -f "$K3S_KCFG"
elif [ "$TARGET" = cloud ]; then
  : # the VM's k3s, already installed (README); checked above
elif ! kind get clusters | grep -qx "$CLUSTER"; then
  CFG=$(mktemp)
  sed "s|@YON_HOME@|$YON_HOME|" "$KIND_CONFIG" > "$CFG"
  kind create cluster --name "$CLUSTER" --config "$CFG"
  rm -f "$CFG"
fi
kubectl config use-context "$CONTEXT"
# A just-restarted k3s refuses connections for a minute; the applies below would fail.
for _ in $(seq 60); do kubectl get --raw /readyz >/dev/null 2>&1 && break; sleep 3; done
kubectl get --raw /readyz >/dev/null || { echo "apiserver not ready: systemctl status $([ "$TARGET" = k3s ] && echo k3s || echo docker)" >&2; exit 1; }

# Step 5: pods pull localhost:5001/<image> through yon-registry on the kind
# network. Same name the host pushes to, so values.yaml refs work on both sides.
# k3s: host containerd reads /etc/rancher/k3s/registries.yaml (Step 4), nothing to do.
if [ "$TARGET" = kind ]; then
docker network connect kind "$REGISTRY" 2>/dev/null || true
docker exec -i "$CLUSTER-control-plane" sh -c \
  'mkdir -p /etc/containerd/certs.d/localhost:5001 && cat > /etc/containerd/certs.d/localhost:5001/hosts.toml' <<EOF
[host."http://$REGISTRY:5000"]
EOF
# The web UI runs this checkout's build (addons/yon-system/yon-ui/local/values.yaml
# names the tag). The restart is for a rerun: a fresh cluster has no yon-ui yet.
echo "building the web UI image (a few minutes the first time)..."
docker buildx build -q -t localhost:5001/yon:e2e --push . >/dev/null
kubectl -n yon-ui rollout restart deploy/yon-ui >/dev/null 2>&1 || true
fi

# Step 6: postgres superuser. CNPG bootstraps from it and provider-sql connects
# with it, so endpoint/port live here too (provider-sql wants endpoint; CNPG has none).
# Only created when missing: regenerating would lock provider-sql out of an initialised DB.
kubectl create namespace platform-db --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# Source namespace for the yon-secrets ClusterSecretStore:
#   kubectl -n yon-secrets create secret generic <service>-secrets --from-literal=KEY=value
kubectl create namespace yon-secrets --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n platform-db get secret yon-pg-superuser >/dev/null 2>&1 ||
  kubectl -n platform-db create secret generic yon-pg-superuser \
    --type=kubernetes.io/basic-auth \
    --from-literal=username=postgres \
    --from-literal="password=$(openssl rand -hex 24)" \
    --from-literal=endpoint=yon-pg-rw.platform-db.svc.cluster.local \
    --from-literal=port=5432

# cert-manager's yon-ca ClusterIssuer signs with this; apply so a new CA replaces the old.
kubectl create namespace cert-manager --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n cert-manager create secret tls yon-ca \
  --cert="$YON_HOME/ca/ca.crt" --key="$YON_HOME/ca/ca.key" --dry-run=client -o yaml | apply_secret

# Keycloak credentials: generated once, kept with the CA so a recreated cluster
# keeps the same logins and client secrets. The realm reads them as ${VAR}s.
if [ ! -f "$YON_HOME/keycloak.env" ]; then
  (umask 077; cat > "$YON_HOME/keycloak.env" <<EOF
KEYCLOAK_ADMIN_PASSWORD=$(openssl rand -hex 16)
YON_USER_PASSWORD=$(openssl rand -hex 12)
ARGOCD_CLIENT_SECRET=$(openssl rand -hex 24)
GRAFANA_CLIENT_SECRET=$(openssl rand -hex 24)
EOF
  )
fi
kubectl create namespace keycloak --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n keycloak create secret generic keycloak-secrets --from-env-file="$YON_HOME/keycloak.env" \
  --dry-run=client -o yaml | apply_secret

# SSO client secrets for ArgoCD and Grafana, from keycloak.env. ArgoCD only
# resolves $<secret>:<key> references in secrets labelled part-of=argocd.
# shellcheck disable=SC1091
. "$YON_HOME/keycloak.env"
for ns in argocd monitoring; do
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
done

# Optional: a read-only token, for private repos. repo-creds match by URL prefix,
# so one secret covers every repo of origin's owner (root app, ApplicationSets).
# $(<file) drops the trailing newline; stdin keeps the token out of argv/ps.
if [ -s "$YON_HOME/github-token" ]; then
  REPO_URL=$(scripts/use-fork.sh --url)
  apply_secret <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: yon-repo-creds
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repo-creds
stringData:
  type: git
  url: ${REPO_URL%/*}
  username: yon
  password: "$(<"$YON_HOME/github-token")"
EOF
elif [ "$TARGET" != k3s ]; then
  # Not on k3s: a missing file there would cut every app off a private platforms repo
  kubectl -n argocd delete secret yon-repo-creds --ignore-not-found >/dev/null
fi
# cloud: the yon-ui build Job clones the YON repo with the same token, if any
# (clusters/cloud/addons/yon-ui.jsonnet); a Job can't read argocd's Secret.
if [ "$TARGET" = cloud ]; then
  kubectl create namespace yon-system --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  if [ -s "$YON_HOME/github-token" ]; then
    apply_secret <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: yon-git-read
  namespace: yon-system
stringData:
  token: "$(<"$YON_HOME/github-token")"
EOF
  else
    kubectl -n yon-system delete secret yon-git-read --ignore-not-found >/dev/null
  fi
  # Off-box backups (docs/agents/cloud-backups.md): one file per Secret key
  BACKUP=$YON_HOME/backup-s3
  if [ -s "$BACKUP/ENDPOINT" ] && [ -s "$BACKUP/BUCKET" ] && [ -s "$BACKUP/ACCESS_KEY_ID" ] &&
     [ -s "$BACKUP/ACCESS_SECRET_KEY" ] && [ -s "$BACKUP/GPG_PUBLIC_KEY" ]; then
    kubectl -n platform-db create secret generic yon-backup-s3 --from-file="$BACKUP" --dry-run=client -o yaml | apply_secret
  elif ! kubectl -n platform-db get secret yon-backup-s3 >/dev/null 2>&1; then
    BACKUP_OFF=1
  fi
fi
# Deploy Jobs push to main with a second, write-scoped PAT (Contents read/write,
# YON repo only). Optional: no file = in-cluster deploys stay off.
if [ -f "$YON_HOME/github-push-token" ]; then
  kubectl create namespace yon-system --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  apply_secret <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: yon-git-push
  namespace: yon-system
stringData:
  token: "$(<"$YON_HOME/github-push-token")"
EOF
  # yon serve reads this, not the Secret: its service account can't read secrets.
  kubectl annotate namespace yon-system yon.dev/deploys=enabled --overwrite >/dev/null
else
  kubectl annotate namespace yon-system yon.dev/deploys- >/dev/null 2>&1 || true
fi
kubectl -n argocd create secret generic argocd-oidc --from-literal=clientSecret="$ARGOCD_CLIENT_SECRET" \
  --dry-run=client -o yaml | apply_secret
kubectl -n argocd label secret argocd-oidc --overwrite app.kubernetes.io/part-of=argocd >/dev/null
kubectl -n monitoring create secret generic grafana-oidc --from-literal=clientSecret="$GRAFANA_CLIENT_SECRET" \
  --from-file=ca.crt="$YON_HOME/ca/ca.crt" --dry-run=client -o yaml | apply_secret

# Step 7: ArgoCD bootstrap; addons/ come through it later.
# Upgraded every run so values changes land; same values = no rollout.
OIDC=$(mktemp)
cat > "$OIDC" <<EOF
name: Keycloak
issuer: https://keycloak.$DOMAIN/realms/yon
clientID: argocd
clientSecret: \$argocd-oidc:clientSecret
requestedScopes: [openid, profile, email]
EOF
# cloud: Keycloak's cert is Let's Encrypt's, which the system roots verify
[ "$TARGET" = cloud ] || printf 'rootCA: |\n%s\n' "$(sed 's/^/  /' "$YON_HOME/ca/ca.crt")" >> "$OIDC"
# argocd-values.yaml names Kind's host; a cloud swaps in its own.
ARGOCD_SET=()
[ "$TARGET" != cloud ] || ARGOCD_SET=(--set "configs.cm.url=https://argocd.$DOMAIN" --set "server.ingress.hostname=argocd.$DOMAIN"
  --set "server.ingress.annotations.cert-manager\.io/cluster-issuer=$YON_ACME_ISSUER")
# Cold image cache on a fresh cluster: the first pulls alone can pass helm's 5m default.
helm upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm -n argocd \
  --version "$ARGOCD_VERSION" -f clusters/argocd-values.yaml "${ARGOCD_SET[@]}" --set-file 'configs.cm.oidc\.config'="$OIDC" --wait --timeout 15m >/dev/null

# Prometheus' resource types first: most addons ship a ServiceMonitor or PodMonitor,
# but the chart that brings the types syncs after them (wave 4), so a new cluster
# spent its retries waiting. kube-prometheus-stack takes them over when it syncs.
# Not on k3s: a running home cluster has them, and its own chart version.
if [ "$TARGET" != k3s ]; then
  KPS=addons/kube-prometheus-stack.yaml
  helm show crds kube-prometheus-stack --repo "$(sed -n 's/^ *repoURL: //p' "$KPS")" \
    --version "$(sed -n 's/^ *targetRevision: "\(.*\)"/\1/p' "$KPS")" | kubectl apply --server-side --force-conflicts -f - >/dev/null
fi

# Step 8: root app pointing ArgoCD at this repo
sed -e "s|@YON_DOMAIN@|$DOMAIN|" -e "s|@YON_PLATFORM@|${YON_PLATFORM:-}|" \
  -e "s|@YON_ACME_EMAIL@|${YON_ACME_EMAIL:-}|" -e "s|@YON_ACME_ISSUER@|${YON_ACME_ISSUER:-}|" "clusters/$TARGET.yaml" | kubectl apply -f -
# cloud: the business's own repo (docs/business-template), optional. ArgoCD
# syncs its argocd/ dir, so edits to its ApplicationSets land by themselves.
# A private repo reads with $YON_HOME/business-token (Contents read-only).
BUSINESS_REPO=$([ "$TARGET" != cloud ] || setting YON_BUSINESS_REPO business-repo)
if [ -n "$BUSINESS_REPO" ]; then
  [[ $BUSINESS_REPO =~ ^https://[^[:space:]\"]+$ ]] || { echo "cloud: YON_BUSINESS_REPO (or $YON_HOME/business-repo) is an https git URL, got '$BUSINESS_REPO'" >&2; exit 1; }
  # A token removed: apply alone would keep the old credentials (stringData keys belong to no field manager)
  [ -s "$YON_HOME/business-token" ] || kubectl -n argocd delete secret business-repo --ignore-not-found >/dev/null
  apply_secret <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: business-repo
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repository
stringData:
  type: git
  url: "$BUSINESS_REPO"
$(# No token = no credentials: an empty password would fail a public repo, and shadow yon-repo-creds
  [ ! -s "$YON_HOME/business-token" ] || printf '  username: yon\n  password: "%s"\n' "$(<"$YON_HOME/business-token")")
EOF
  kubectl apply -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: business
  namespace: argocd
spec:
  project: default
  source: { repoURL: "$BUSINESS_REPO", targetRevision: main, path: argocd }
  destination: { server: https://kubernetes.default.svc, namespace: argocd }
  syncPolicy:
    automated: { prune: true, selfHeal: true }
    syncOptions: [ServerSideApply=true]
EOF
fi
# The ingress URL needs ingress-nginx, cert-manager and Keycloak, which take
# minutes to sync; port-forward works now. 80 because server.insecure (TLS ends
# at the ingress), 8090 because kind.yaml holds host 8080. Admin, since SSO
# redirects to argocd.yon.localhost.
cat <<EOF

ArgoCD is up; addons are syncing (ingress, Keycloak take a few minutes). Watch now:
  kubectl -n argocd port-forward svc/argocd-server 8090:80   then http://localhost:8090
  user admin, password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d

EOF

# Step 9: *.yon.localhost resolves to ::1 off the host, so in-cluster callers
# never reach the ingress. The OIDC issuer URL must be the same string for the
# browser, pods and the apiserver, so route the name to the ingress controller.
# ponytail: local only. Cloud environments get real DNS and none of this.
if [ "$TARGET" = cloud ]; then
  : # public DNS: *.$DOMAIN is the VM for browsers, pods and the apiserver alike
elif [ "$TARGET" = k3s ]; then
  # Pods: the k3s repo's coredns-custom addon (GitOps). The apiserver is a
  # host process: it needs the host's /etc/hosts line and a loopback redirect
  # 443 -> 8443 (the hostNetwork ingress can't take 443: Tailscale holds it).
  echo "waiting for ingress-nginx on 127.0.0.1:8443 (OIDC issuer routing)..."
  for _ in $(seq 60); do
    timeout 2 bash -c ': </dev/tcp/127.0.0.1/8443' 2>/dev/null && break
    sleep 5
  done
  timeout 2 bash -c ': </dev/tcp/127.0.0.1/8443' 2>/dev/null || { echo "ingress-nginx never came up" >&2; exit 1; }
  HOST_OK=1
  if ! grep -qE '^127\.0\.0\.1\s+keycloak\.yon\.localhost(\s|$)' /etc/hosts; then
    HOST_OK=
    echo "The apiserver resolves keycloak.yon.localhost through the host's /etc/hosts:" >&2
    say "echo '127.0.0.1 keycloak.yon.localhost' | sudo tee -a /etc/hosts"
  fi
  # The portless entry points (v2 gotcha 19): 127.0.0.1 for host clients, yon0's
  # 10.88.0.1 for pods, the LAN IP dnsmasq answers *.home with for LAN and
  # tailnet clients. dnsmasq's config is the one place the LAN IP lives.
  # Only the OUTPUT side is probed: PREROUTING can't be tested from the host.
  LAN_IP=$(grep -oP 'address=/\.home/\K[0-9.]+' "$YON_HOMELAB/platforms/yon/services/dns/service.yaml")
  if ! timeout 2 bash -c ': </dev/tcp/127.0.0.1/443' 2>/dev/null ||
     ! timeout 2 bash -c ': </dev/tcp/10.88.0.1/443' 2>/dev/null ||
     ! timeout 2 bash -c ": </dev/tcp/$LAN_IP/443" 2>/dev/null; then
    HOST_OK=
    # ufw doesn't own the nat table, so a reload can add the rule twice: harmless.
    echo "Nothing on 127.0.0.1:443, 10.88.0.1:443 or $LAN_IP:443. Put this at the top of /etc/ufw/before.rules (above *filter):" >&2
    cat >&2 <<EOF
*nat
:PREROUTING ACCEPT [0:0]
:OUTPUT ACCEPT [0:0]
-A OUTPUT -d 127.0.0.1/32 -p tcp --dport 443 -j REDIRECT --to-ports 8443
-A OUTPUT -d 10.88.0.1/32 -p tcp --dport 443 -j REDIRECT --to-ports 8443
-A PREROUTING -d 10.88.0.1/32 -p tcp --dport 443 -j REDIRECT --to-ports 8443
-A OUTPUT -d $LAN_IP/32 -p tcp --dport 443 -j REDIRECT --to-ports 8443
-A PREROUTING -d $LAN_IP/32 -p tcp --dport 443 -j REDIRECT --to-ports 8443
COMMIT
EOF
    echo "then reload ufw:" >&2
    say "sudo ufw reload"
  fi
  [ -n "$HOST_OK" ] || { echo "rerun yon up once the host is set up" >&2; exit 1; }
else
echo "waiting for ingress-nginx (OIDC issuer routing)..."
for _ in $(seq 60); do
  INGRESS_IP=$(kubectl -n ingress-nginx get svc ingress-nginx-controller -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
  [ -n "$INGRESS_IP" ] && break
  sleep 5
done
[ -n "$INGRESS_IP" ] || { echo "ingress-nginx never came up" >&2; exit 1; }
# Pods: CoreDNS (kubeadm-owned, not ArgoCD's). Its reload plugin picks this up in ~30s.
COREFILE=$(kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}')
if ! grep -q yon.localhost <<<"$COREFILE"; then
  COREFILE=$(sed 's|^    ready$|    ready\n    rewrite name regex (.+)\\.yon\\.localhost\\.$ ingress-nginx-controller.ingress-nginx.svc.cluster.local. answer auto|' <<<"$COREFILE")
  kubectl -n kube-system create cm coredns --from-literal=Corefile="$COREFILE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
fi
# Apiserver: host network, so it uses the node's resolver, not CoreDNS. Docker
# rewrites /etc/hosts on every container start: rerun yon up after a node restart.
docker exec "$CLUSTER-control-plane" sh -c \
  "grep -v ' keycloak.yon.localhost\$' /etc/hosts > /tmp/hosts; echo '$INGRESS_IP keycloak.yon.localhost' >> /tmp/hosts; cat /tmp/hosts > /etc/hosts"
fi

# Step 10: realm.yaml over the live realm (Keycloak's DB outlives its import),
# then Keycloak clients for auth: true services (a fresh DB has none).
scripts/app-clients.sh

cat <<EOF

YON is up. Watch:   kubectl -n argocd get applications -w
Apps, once synced:    https://<service>.$DOMAIN$([ "$TARGET" = cloud ] || echo "  (trust: curl --cacert $YON_HOME/ca/ca.crt)")

ArgoCD / Grafana:     https://argocd.$DOMAIN, https://grafana.$DOMAIN
  use the Keycloak button (ArgoCD's username/password form is its local admin only)
  users:    $([ "$TARGET" = cloud ] && echo "owner (yon-admins; sets up TOTP at first login)" || echo "owner (admin), alice (team-alpha), bob (team-beta)")
  password: grep YON_USER_PASSWORD $YON_HOME/keycloak.env
ArgoCD break-glass:   username/password form, user admin
  password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
Keycloak console:     https://keycloak.$DOMAIN/admin, user admin$([ "$TARGET" = cloud ] && echo " (tailnet only: clusters/cloud/README.md)")
  password: grep KEYCLOAK_ADMIN_PASSWORD $YON_HOME/keycloak.env
EOF
if [ -n "${BACKUP_OFF:-}" ]; then
  cat >&2 <<EOF

WARNING: backups are OFF. Nothing on this VM is copied off it: losing the VM loses
Keycloak, every app database and every yon secret. Put ENDPOINT, BUCKET,
ACCESS_KEY_ID, ACCESS_SECRET_KEY and GPG_PUBLIC_KEY files in $YON_HOME/backup-s3/
(docs/agents/cloud-backups.md), then rerun yon up.
EOF
fi
