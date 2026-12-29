# Cloud profile: one business on one VM

`yon up --target cloud` runs one business's own YON on a single k3s VM, on any provider with Ubuntu images (Hetzner is the example; [ADR 0004](../../docs/adr/0004-public-demo-on-hetzner.md)). Roots: `clusters/cloud.yaml`. Overlay: `addons/` here. Kube and SSH go over Tailscale only; the internet sees 80 and 443.

## Fresh VM

You need: a domain whose DNS you control, a Tailscale account (your machine already on the tailnet), and a VM provider account. A private YON repo also needs a GitHub token that reads it.

1. **Settings** (on your machine, never in git). Use a `YON_HOME` of its own, so the homelab target stays as it is:
   ```sh
   export YON_HOME=~/.config/yon-<platform>
   mkdir -p $YON_HOME && cd $YON_HOME
   echo <domain> > domain; echo <platform> > platform; echo ops@<domain> > acme-email
   echo letsencrypt-staging > acme-issuer        # first bring-up: no rate limits, untrusted certs
   (umask 077; read -rsp 'read token: ' T; printf %s "$T" > github-token)        # only for a private YON repo: Contents read-only
   (umask 077; read -rsp 'push token: ' T; printf %s "$T" > github-push-token)   # optional: deploys from the UI
   # Tailscale admin > Settings > Keys: one-off (not reusable), expires in 1h: create the VM within the hour. It lands in the VM's user data.
   (umask 077; read -rsp 'tailscale key: ' T; printf %s "$T" > tailscale-authkey)
   ```
   Optional, also read on every `yon up`:
   - **Backups** (strongly advised; `yon up` warns while they're off): `$YON_HOME/backup-s3/` with `ENDPOINT`, `BUCKET`, `ACCESS_KEY_ID`, `ACCESS_SECRET_KEY` and `GPG_PUBLIC_KEY` files ([cloud-backups](../../docs/agents/cloud-backups.md)). `yon up` makes the `yon-backup-s3` Secret from them.
   - **Business repo** ([template](../../docs/business-template/README.md)): `echo <https url> > business-repo`, plus `business-token` (read-only) if it's private. `yon up` adds the ArgoCD repo secret and an Application `business` that syncs its `argocd/` dir.
2. **User data.** Run `yon up --target cloud` from the YON checkout. With no `cloud` context, it writes `$YON_HOME/cloud-init.yaml` (from [`cloud-init.yaml`](cloud-init.yaml): domain, VM name `yon-<platform>`, the key) and stops. The file joins the tailnet with Tailscale SSH, writes k3s's registry mirror and config (`--disable traefik,servicelb`, the Tailscale IP as a TLS SAN, the apiserver OIDC flags for `https://keycloak.<domain>/realms/yon`), and installs k3s.
3. **VM.** Create an Ubuntu LTS VM (x86_64 or arm64, 4 vCPU; 8 GB at the very least, since the platform alone uses about 7 GB; 16 GB leaves room for apps) and paste `$YON_HOME/cloud-init.yaml` as its user data (Hetzner: *Cloud config*; DigitalOcean, AWS, Vultr: *User data*). Firewall: inbound TCP 80 and 443 only. Delete the file once the VM is up.
4. **DNS.** `*.<domain>` A record to the VM's public IP (and AAAA if it has IPv6).
5. **Bring-up.** Run `yon up --target cloud` again once `yon-<platform>` shows on the tailnet (cloud-init takes 2 to 5 minutes). It fetches the kubeconfig over Tailscale SSH (`ssh root@yon-<platform>`; if your tailnet policy uses SSH *check* mode, it prints a login URL first) into the first `KUBECONFIG` file (default `~/.kube/config`) as context `cloud`, on the Tailscale IP. Then it installs ArgoCD, syncs the addons and seeds the realm. The yon-ui image builds on the cluster itself (Job `yon-ui-build-<tag>` in `yon-system`).
6. **Real certs.** Once the hosts answer with staging certs, `echo letsencrypt > $YON_HOME/acme-issuer` and run `yon up` again.

**Where providers differ:**
- **Firewall.** Hetzner, DigitalOcean and AWS filter outside the VM (a firewall or security group: open 80 and 443). Oracle's Ubuntu images also ship host iptables rules that drop 80/443: allow them on the VM too. No provider needs 22 or 6443 open: both go over Tailscale.
- **ARM.** arm64 works (Hetzner CAX, AWS Graviton, Oracle Ampere): every image YON runs is multi-arch, and the YON image's Railpack stage picks its binary per arch. App images build on the VM's own buildkitd, so they match its arch.
- **IPv6.** An IPv6-only VM (no public IPv4) can't reach GitHub, which ArgoCD and the builds clone from: keep a public IPv4. Add an AAAA record only if 80 and 443 are open on IPv6 too. Let's Encrypt prefers AAAA when there is one.
- **Hostname.** Tailscale names the VM `yon-<platform>`; to use another name, `echo <name> > $YON_HOME/vm` before step 2.

## Logins

- `owner` (group `yon-admins`) signs in at `https://argocd.<domain>`, `https://grafana.<domain>` and `https://yon.<domain>`. The password is `grep YON_USER_PASSWORD $YON_HOME/keycloak.env`, and the first login sets up TOTP.
- **kubectl through Keycloak.** The apiserver maps the token's `email` to user `oidc:<email>` and its groups to `oidc:<group>`. `addons/oidc-rbac.yaml` binds `oidc:yon-admins` to cluster-admin, and `charts/yon-project` binds `oidc:<platform>-{admin,member,viewer}` in each project. With [kubelogin](https://github.com/int128/kubelogin) installed (`kubectl krew install oidc-login`):
  ```sh
  kubectl config set-credentials cloud-oidc \
    --exec-api-version=client.authentication.k8s.io/v1 --exec-interactive-mode=IfAvailable \
    --exec-command=kubectl --exec-arg=oidc-login --exec-arg=get-token \
    --exec-arg=--oidc-issuer-url=https://keycloak.<domain>/realms/yon \
    --exec-arg=--oidc-client-id=kubernetes --exec-arg=--oidc-extra-scope=email
  kubectl config set-context cloud-oidc --cluster=cloud --user=cloud-oidc
  kubectl --context cloud-oidc auth whoami     # browser login, then: oidc:<owner's email>, groups oidc:yon-admins
  ```
  The `cloud` context keeps k3s's admin certificate as break-glass. Keep it on your machine only.
- **Keycloak admin console** (`admin`, `grep KEYCLOAK_ADMIN_PASSWORD $YON_HOME/keycloak.env`). It answers only the tailnet (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`) and the VM's loopback (`addons/keycloak.jsonnet`). From the internet, `/admin` and `/realms/master` return 403. Public DNS sends you to the public IP, so pin the name to the VM's tailnet IP on your machine, then open `https://keycloak.<domain>/admin`:
  ```sh
  echo "$(tailscale ip -4 <vm>) keycloak.<domain>" | sudo tee -a /etc/hosts
  ```
  On the VM itself: `curl --resolve keycloak.<domain>:443:127.0.0.1 ...`.

## What an app image needs

`yon up --target cloud` runs one business's YON on one VM (`clusters/cloud.yaml`): its domain from `YON_DOMAIN`, its one platform from `YON_PLATFORM` (env, or files of those names in `~/.config/yon`). `yon add` gives a service the host `<name>.<domain>`, with the same `<project>-<svc>` name a k3s service gets under `.home`, over https with a Let's Encrypt certificate. App namespaces enforce Pod Security `restricted`, so the chart gives every container (init containers, sidecars and jobs too) `runAsNonRoot`, uid/gid/fsGroup `65532`, no privilege escalation, no capabilities and the `RuntimeDefault` seccomp profile. A service's own `securityContext` (`service.pod` or a container's) wins, but must stay within `restricted`. What that means for an image:

- It must work as an arbitrary non-root uid: its files readable by any user, and anything it writes outside `/tmp` goes on a volume (fsGroup 65532 makes it writable). The `yon new` starter's images (numeric `USER`, root-owned read-only app files) already do.
- Railpack-built images (no Dockerfile) set no `USER` and run as root elsewhere; on cloud they run as 65532, which works while the app only reads its own files under `/app`.
- Root filesystems stay writable (no `readOnlyRootFilesystem`), and an app that needs root, a capability or a host path is refused.

## Status (2026-12-18)

**Not yet run on a real VM, and not ready for the internet:** the registry and buildkitd accept unauthenticated connections from any pod, and ingress-nginx is archived upstream. The bring-up was rehearsed locally:

**Rehearsed** (2026-12-18, `rancher/k3s` v1.37.4 in Docker at 4 CPUs and 10 GB, the stable channel a VM gets; domain `172.29.0.10.nip.io`, issuer `letsencrypt-staging`; no Tailscale):
- `yon up --target cloud` wrote the user data. It passes `cloud-init schema`. k3s ran with its `config.yaml` and `registries.yaml`, then `yon up` fetched the kubeconfig as context `cloud` (through an `ssh` stand-in) and ran to the end;
- every ArgoCD app Synced/Healthy, except `yon-ui`, whose oauth2-proxy needs a trusted Keycloak cert, i.e. real ACME. With verification skipped by hand, it redirected to Keycloak's login page;
- the `yon-ui-build-<tag>` Job built into the in-cluster registry. Keycloak answered `/realms/yon`, and `/admin` and `/realms/master` returned 403 from off the tailnet;
- the starter's FastAPI backend (`cmd/yon/internal/templates`), rendered by the cluster's own `projects`/`project-services` ApplicationSet settings, ran with a YonPostgres DB under Pod Security restricted (a privileged pod was refused), and served `/api/visits` through the ingress;
- backups into a throwaway MinIO: archiving on, base backup, WAL and the encrypted secrets dump;
- realm sync: the owner was untouched and a drifted client was reset;
- `yon add --dry-run` wrote hosts on the cloud domain.

The platform used about 7 GB of RAM.

**Never run:**
- real ACME (HTTP-01 needs public DNS and 80);
- real DNS;
- Tailscale itself (join, SSH, TLS SAN on its IP);
- kubelogin against the apiserver (needs a trusted Keycloak cert);
- real Hetzner Object Storage;
- an arm64 VM (the image builds for arm64; nothing ran on one);
- a private business repo with its token.

**Known gaps** (each also has a `shortcut:` comment in the code):
- Railpack images run as uid 65532 on cloud. They work only if they never write outside `/tmp` or a volume. `readOnlyRootFilesystem` is off.
- Realm sync on cloud: an edit to an existing user (email, groups) is a console change.
- Backups:
  - whether app DB passwords match after a restore onto a new VM is untested;
  - turning backups on restarts yon-pg once.
- Business clusters: chart tags are cut on each release to `main`, and the template pins (and its `acme.example` issuer placeholder) are set by hand.
- The template's ApplicationSets don't set `restrictEgress` (no `frontDoor` for this cluster's ingress), unlike the cloud root's.
- On the first `yon up`, the ExternalSecret for yon-ui backs off (up to ~5 min) before app-clients.sh has made its source secret. It recovers by itself.

**Next:** close the two gaps above, then one VM with these steps, staging issuer first, then `letsencrypt`.
