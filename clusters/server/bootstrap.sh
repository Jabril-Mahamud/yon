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
APT=/etc/apt/apt.conf.d
LOGS=/var/lib/rancher/k3s/server/logs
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
# Who changed what, who read a Secret, who opened a shell: names only, never a
# request's content, so no secret value lands in the log. The first match wins.
cat > "$CONF/audit.yaml" <<'YAML'
apiVersion: audit.k8s.io/v1
kind: Policy
omitStages: [RequestReceived]
rules:
  # Heartbeats, and "may I?" questions components ask all day
  - level: None
    resources:
      - { group: coordination.k8s.io, resources: [leases] }
      - { group: "", resources: [events] }
      - { group: events.k8s.io, resources: [events] }
      - { group: authentication.k8s.io, resources: [tokenreviews] }
      - { group: authorization.k8s.io }
  - level: Metadata
    resources:
      - { group: "", resources: [secrets, pods/exec, pods/attach, pods/portforward, pods/proxy, services/proxy] }
  # The cluster's own parts reading everything else
  - level: None
    verbs: [get, list, watch]
    userGroups: [system:serviceaccounts, system:nodes]
  - level: None
    verbs: [get, list, watch]
    users: [system:apiserver, system:kube-controller-manager, system:kube-scheduler, system:kube-proxy, system:k3s-controller]
  # Health checks and API discovery
  - level: None
    nonResourceURLs: ["/healthz*", "/livez*", "/readyz*", "/version", "/openapi/*", "/api", "/api/*", "/apis", "/apis/*", "/metrics*"]
  - level: Metadata
YAML
mkdir -p "$LOGS" && chmod 700 "$LOGS"
# k3s reads this itself. No traefik or servicelb of its own: YON's Traefik runs on
# the host network. The same claims and oidc: prefixes as kind-up's Step 3 for Kind and k3s.
cat > "$CONF/config.yaml" <<YAML
# Written by YON (clusters/server/bootstrap.sh)
disable: [traefik, servicelb]
tls-san: ["$ADMIN_HOST"]
# Secrets are encrypted in k3s's database; the key is a file on this machine
secrets-encryption: true
kube-apiserver-arg:
  - "audit-policy-file=$CONF/audit.yaml"
  - "audit-log-path=$LOGS/audit.log"
  - "audit-log-maxage=30"
  # An idle server writes about 600 MB a day, a 15th of that compressed
  - "audit-log-maxbackup=200"
  - "audit-log-maxsize=100"
  - "audit-log-compress=true"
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
apt-get update -q
# A new VM is often still running its own first apt: wait for it
DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -yq tzdata unattended-upgrades
# Ubuntu's security updates, every night. A new kernel only counts after a
# reboot: that night, clear of the backups (03:00) and image clean-up (04:43).
cat > "$APT/52yon-unattended-upgrades" <<'APTCONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "06:30";
APTCONF
# On by default, except on some minimal images
systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
curl -sfL https://get.k3s.io | sh -
