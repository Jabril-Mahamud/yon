# YON on k3s

For a machine that is always on: `yon up --target k3s` (sticky). The host's k3s config, addons and platforms live in a repo of their own; point `YON_HOMELAB` (or `~/.config/yon/homelab`) at its checkout. It needs `clusters/k3s.yaml`, `k3s.yaml` and `k3s-registries.yaml`, and reads these charts by tag, in ArgoCD's multi-source form (as [`platform.jsonnet`](../clusters/server/addons/platform.jsonnet) does). `--target kind` switches to the sandbox; only one runs at a time, since both want host 8080 (k3s also takes :80) and `127.0.0.1:443`, so stop k3s (`k3s-killall.sh`) before `yon up --target kind`, and `yon down` Kind before going back. `yon down` refuses on k3s (it's systemd's).

YON never runs sudo. On the first `yon up --target k3s` it prints what to run and exits; rerun it after each step:

1. Move any old data dir aside first: a fresh k3s on an existing `/var/lib/rancher/k3s` boots the old cluster state (`sudo mv /var/lib/rancher/k3s /var/lib/rancher/k3s.old`).
2. Install k3s (`curl -sfL https://get.k3s.io | sh -`), then the config yon prints: `k3s.yaml` (rendered to `~/.config/yon/k3s/config.yaml`) and `k3s-registries.yaml` into `/etc/rancher/k3s/`, then `sudo systemctl restart k3s`. YON merges `/etc/rancher/k3s/k3s.yaml` into `~/.kube/config` as context `k3s` (previous file kept as `config.bak`).
3. Once ingress-nginx is up (https on 8443, hostNetwork): `127.0.0.1 keycloak.yon.localhost` in `/etc/hosts`, and `443 -> 8443` redirects for `127.0.0.1` and the host's fixed `10.88.0.1` (a dummy interface) as a `*nat` block at the top of `/etc/ufw/before.rules` (yon up prints it), then `sudo ufw reload`. A reload can add the rules twice; harmless.

ufw's FORWARD policy must allow the pod and service CIDRs (`10.42.0.0/16`, `10.43.0.0/16`).

Apps are served at `http://<name>.home` (LAN names, plain http).
