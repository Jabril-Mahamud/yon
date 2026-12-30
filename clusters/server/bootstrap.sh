#!/usr/bin/env bash
# Turns an Ubuntu machine (x86_64 or arm64) into a YON server: k3s, with the
# registry mirror and an apiserver that trusts this domain's Keycloak. One script,
# two ways in: a new cloud VM's user data (cloud-init runs a #! script once, as
# root), or run by hand as root on a machine you already have.
# Don't use this file as it is: `yon up --target server` writes it filled in to
# $YON_HOME/bootstrap.sh (never in git).
set -euo pipefail
VM='@YON_VM@'                 # Tailscale name; empty = no Tailscale (admin-ssh is set)
TS_AUTHKEY='@TS_AUTHKEY@'
ADMIN_HOST='@YON_ADMIN_HOST@' # the host in admin-ssh; empty with Tailscale
CA_B64='@YON_CA@'             # issuer yon-ca: the CA that signs Keycloak's certificate

[ "$(id -u)" = 0 ] || { echo "run this as root (sudo)" >&2; exit 1; }
CONF=/etc/rancher/k3s
if [ -e "$CONF/config.yaml" ] && ! grep -q '^# Written by YON' "$CONF/config.yaml"; then
  echo "$CONF/config.yaml isn't YON's: this machine already runs a k3s of its own" >&2; exit 1
fi

if [ -n "$VM" ]; then
  curl -fsSL https://tailscale.com/install.sh | sh
  # Kube and SSH go over the tailnet only: the provider firewall opens 80 and 443
  tailscale up --ssh --hostname="$VM" --auth-key="$TS_AUTHKEY"
  ADMIN_HOST=$(tailscale ip -4)
fi

mkdir -p "$CONF"
# Host containerd pulls localhost:5001/<image> (every values.yaml ref) from
# yon-registry's fixed ClusterIP (clusters/server/addons/registry.yaml):
# kube-proxy routes host traffic to ClusterIPs too.
cat > "$CONF/registries.yaml" <<'YAML'
mirrors:
  "localhost:5001":
    endpoint:
      - "http://10.43.200.1:5000"
YAML
# k3s reads this itself. No traefik or servicelb of its own: YON's Traefik runs on
# the host network. The same claims and oidc: prefixes as kind-up's Step 3 for Kind and k3s.
cat > "$CONF/config.yaml" <<YAML
# Written by YON (clusters/server/bootstrap.sh)
disable: [traefik, servicelb]
tls-san: ["$ADMIN_HOST"]
kube-apiserver-arg:
  - "oidc-issuer-url=https://keycloak.@YON_DOMAIN@/realms/yon"
  - "oidc-client-id=kubernetes"
  - "oidc-username-claim=email"
  - "oidc-username-prefix=oidc:"
  - "oidc-groups-claim=groups"
  - "oidc-groups-prefix=oidc:"
YAML
if [ -n "$CA_B64" ]; then
  base64 -d <<<"$CA_B64" > "$CONF/yon-ca.crt"
  echo "  - \"oidc-ca-file=$CONF/yon-ca.crt\"" >> "$CONF/config.yaml"
fi
# A minimal Ubuntu ships none, and Kubernetes then refuses every CronJob with a timeZone
[ -e /usr/share/zoneinfo/Etc/UTC ] || { apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -yq tzdata; }
curl -sfL https://get.k3s.io | sh -
