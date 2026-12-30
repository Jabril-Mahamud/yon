# Server profile: one business on one machine

`yon up --target server` runs one business's own YON on a single Ubuntu machine: a rented VM, a box in the office, or one of each. They run the same thing and differ only in settings. Roots: `clusters/server.yaml`. Overlay: `addons/` here.

- [In the cloud](#in-the-cloud): Let's Encrypt certificates, Tailscale for the admin.
- [On your own server](#on-your-own-server): your own CA and plain SSH; nothing about it has to be public.
- [Both (hybrid)](#both-hybrid): two servers, one repo.

**Not run on a real machine yet, and not ready for the internet**: see [Status](#status).

## Settings

A server reads two repos: this one for YON itself, at a release tag, and **the business's own repo** for its `platforms/`, at `main`. Start that one from the [template](../../docs/business-template/README.md) first. So there are two checkouts:

- `yon up` runs in the **YON checkout** (its scripts bring the server up);
- `yon project create`, `yon secret`, `yon rm` and the rest run in the **business's checkout**, on `main`. They refuse the YON one.

One file each in `$YON_HOME`, or the environment variable. Never in git. `yon up` checks every value and stops at a bad one.

| File | Env | Meaning | Default |
|:--|:--|:--|:--|
| `domain` | `YON_DOMAIN` | apps live at `<name>.<domain>` | required |
| `platform` | `YON_PLATFORM` | the business's platform: `platforms/<platform>/` in its repo | required |
| `repo` | `YON_REPO_URL` | https git URL of the business's repo. Not the YON repo or its URL in another spelling | required |
| `site` | `YON_SITE` | which settings folder this place uses: `<service>/<site>/values.yaml` | `local` |
| `issuer` | `YON_ISSUER` | `letsencrypt`, `letsencrypt-staging` (a first try: no rate limits, untrusted certs, so logins fail) or `yon-ca` (your own CA) | `letsencrypt` |
| `acme-email` | `YON_ACME_EMAIL` | the owner's email, and where Let's Encrypt writes | required; `owner@<domain>` with `yon-ca` |
| `admin-ssh` | `YON_ADMIN_SSH` | `user@host`: how `yon up` reaches the machine | `root@yon-<platform>` over Tailscale |
| `admin-cidrs` | `YON_ADMIN_CIDRS` | networks allowed to Keycloak's admin pages, comma-separated. Replaces the default, so list all you need | the Tailscale ranges and loopback |

Start every site with a `YON_HOME` and a kubeconfig of its own, because each one's kubectl context is called `server`:

```sh
export YON_HOME=~/.config/yon-<platform> KUBECONFIG=~/.config/yon-<platform>/kubeconfig
mkdir -p $YON_HOME && cd $YON_HOME
echo <domain> > domain; echo <platform> > platform; echo https://github.com/<business>/<repo>.git > repo
# Tokens, each fine-grained and for one repo:
(umask 077; read -rsp 'repo token: ' T; printf %s "$T" > repo-token)          # the business's repo, if private: Contents read-only
(umask 077; read -rsp 'push token: ' T; printf %s "$T" > github-push-token)   # the business's repo, for deploying apps: Contents read/write
(umask 077; read -rsp 'read token: ' T; printf %s "$T" > github-token)        # only for a private copy of the YON repo: Contents read-only
```

The push token also clones the app's repo, so a private one needs read access added to it.

**Backups** are optional, also read on every `yon up` (strongly advised; `yon up` warns while they're off): `backup-s3/` with `ENDPOINT`, `BUCKET`, `ACCESS_KEY_ID`, `ACCESS_SECRET_KEY` and `GPG_PUBLIC_KEY` files ([server-backups](../../docs/agents/server-backups.md)).

## In the cloud

You need a domain whose DNS you control, a Tailscale account (your machine already on the tailnet) and a VM provider account. Kube and SSH go over Tailscale only; the internet sees 80 and 443.

1. **Settings.** On top of the ones above:
   ```sh
   echo ops@<domain> > acme-email; echo letsencrypt-staging > issuer
   # Tailscale admin > Settings > Keys: one-off (not reusable), expires in 1h: create the VM within the hour. It lands in the VM's user data.
   (umask 077; read -rsp 'tailscale key: ' T; printf %s "$T" > tailscale-authkey)
   ```
2. **Bootstrap script.** Run `yon up --target server` from the YON checkout. With no `server` context yet, it writes `$YON_HOME/bootstrap.sh` ([`bootstrap.sh`](bootstrap.sh) filled in) and stops. The script joins the tailnet, writes k3s's config (registry mirror, no traefik or servicelb, logins through `https://keycloak.<domain>`) and installs k3s.
3. **VM.** Create an Ubuntu LTS VM (x86_64 or arm64, 4 vCPU; 8 GB at the very least, since YON alone uses about 7 GB; 16 GB leaves room for apps) and paste the whole script as its user data (Hetzner: *Cloud config*; DigitalOcean, AWS, Vultr: *User data*). Firewall: inbound TCP 80 and 443 only. Delete the file once the VM is up.
4. **DNS.** `*.<domain>` A record to the VM's public IP (and AAAA if it has IPv6).
5. **Bring-up.** Run `yon up --target server` again once `yon-<platform>` shows on the tailnet (2 to 5 minutes). It fetches the kubeconfig over Tailscale SSH (if your tailnet policy uses SSH *check* mode, run `ssh root@yon-<platform>` once first), installs ArgoCD, syncs the addons and seeds the realm.
6. **Real certs.** Once the hosts answer with staging certs, `echo letsencrypt > $YON_HOME/issuer` and run `yon up` again.

**Where providers differ:**
- **Firewall.** Hetzner, DigitalOcean and AWS filter outside the VM (a firewall or security group: open 80 and 443). Oracle's Ubuntu images also ship host iptables rules that drop 80/443: allow them on the VM too.
- **ARM.** arm64 should work (Hetzner CAX, AWS Graviton, Oracle Ampere): every image YON runs is multi-arch, and app images build on the server itself.
- **IPv6.** An IPv6-only VM can't reach GitHub, which ArgoCD and the builds clone from: keep a public IPv4. Add an AAAA record only if 80 and 443 are open on IPv6 too.
- **Hostname.** Tailscale names the VM `yon-<platform>`; for another name, `echo <name> > $YON_HOME/vm` before step 2.

## On your own server

You need an Ubuntu machine on x86_64 or arm64 (4 cores, 16 GB) with nothing else on ports 80, 443 and 6443, SSH to it as root or as a user with passwordless sudo, and a DNS server your users' machines ask. It needs outbound internet for images and git; nothing has to reach it from outside.

1. **Settings.** On top of the ones above, with your own names and networks:
   ```sh
   echo yon-ca > issuer                                # no Let's Encrypt, no email
   echo admin@192.168.1.10 > admin-ssh                 # no Tailscale; kubectl uses this host too, on 6443
   echo 192.168.1.0/24,127.0.0.1/32 > admin-cidrs      # who may open Keycloak's admin pages
   ```
   Pick the issuer and the address before the next step: both go into the machine's k3s config. To change them later, edit `/etc/rancher/k3s/config.yaml` there (`oidc-ca-file`, `tls-san`), restart k3s, and rerun `yon up`. Don't put the pods' own range (`10.42.0.0/16`) inside `admin-cidrs`: every app could then open the admin pages.
2. **Bootstrap.** `yon up --target server` writes `$YON_HOME/bootstrap.sh`, the same script a cloud VM gets as user data, minus Tailscale and plus your CA's certificate. Run it on the machine as root, then delete it:
   ```sh
   scp $YON_HOME/bootstrap.sh admin@192.168.1.10: && ssh -t admin@192.168.1.10 sudo bash bootstrap.sh
   ```
   It refuses a machine that already has a k3s config of its own.
3. **Network.** In your DNS, point `*.<domain>` at the machine. The machine itself must resolve it too: ArgoCD, Grafana and the Kubernetes API log in at `https://keycloak.<domain>`. Let users reach 80 and 443, and only admins 22 and 6443.
4. **Bring-up.** Run `yon up --target server` again.
5. **Trust the CA.** `$YON_HOME/ca/ca.crt` signs every address. Install it in your users' browsers or device management. Never share `ca.key` beside it: whoever has it can fake any site to those users. Keep a copy somewhere safe, because losing `$YON_HOME` means a new CA to trust.

Apps in the cluster don't trust that CA by themselves (as on the Kind sandbox): one that calls `https://keycloak.<domain>` itself needs the CA in its image.

A machine the internet can reach on port 80 can use `letsencrypt` instead, and one on your tailnet can leave `admin-ssh` out: the settings are independent.

## Both (hybrid)

Two servers, one `repo`. Each is a complete YON of its own: its own Keycloak, databases, secrets and backups. Nothing is shared or copied between them but git.

- **One site name each.** Same `platform` and `repo`, a different `domain` and `site` (say `cloud` and `office`), and a `YON_HOME` and `KUBECONFIG` each. `yon up` refuses to bring one site up on the other's cluster.
- **A service runs where it has a folder.** `service.yaml` is shared; `<service>/<site>/values.yaml` holds that place's hosts and image. With both folders it runs at both, with one at one. Projects (`project.yaml`) exist at both.
- **Take a service off a site with `yon rm`**, run against that site. Deleting its folder by hand makes ArgoCD drop the app but leaves the app's pods and database running, on purpose: a bad commit can't delete data.
- **Each builds its own images** into its own registry, so deploy to each site.
- **One release each.** Upgrade one site, look, then the other.

## Releases

[`release`](release) holds one tag of this repo. Addons, charts and the YON UI image all come from it, so nothing merged here reaches a server until you say so. Only the business's `platforms/` is read from `main`, of its own repo.

To upgrade, check out the newer tag in your YON checkout and run `yon up --target server`. `YON_RELEASE=<tag or commit>` overrides the file for a rehearsal.

v0.3.0 is the first release a server can run. Cut each release with this file set to its own tag.

## What the bootstrap hardens

- **Secrets are encrypted** in k3s's database. The key is on the same machine (`/var/lib/rancher/k3s/server/cred`): it protects a copied database file, not a machine someone has root on. A rebuilt server makes its own key, so there is none to back up.
- **Audit log**, `/var/lib/rancher/k3s/server/logs/audit.log`, root only: every change, every read of a Secret, every shell into a pod, and what people read, with the name of who did it. It never holds a request's content. Kept 30 days, compressed (at most about 1.5 GB), and only on this machine.
- **Ubuntu's security updates** install every night. If one needs a reboot, the machine reboots at 06:30 its own time, and every app is down for a few minutes. To pick the moment yourself, set `Automatic-Reboot "false"` in `/etc/apt/apt.conf.d/52yon-unattended-upgrades`.

k3s isn't an Ubuntu package, so this doesn't update it. Do that by hand on the machine, one minor version at a time: `curl -sfL https://get.k3s.io | sudo INSTALL_K3S_VERSION=<version> sh -` (its config stays).

## Logins

- `owner` (group `yon-admins`) signs in at `https://argocd.<domain>`, `https://grafana.<domain>` and `https://yon.<domain>`. The password is `grep YON_USER_PASSWORD $YON_HOME/keycloak.env`, and the first login sets up TOTP and asks for a name.
- **kubectl through Keycloak.** The apiserver maps the token's `email` to user `oidc:<email>` and its groups to `oidc:<group>`. `addons/oidc-rbac.yaml` binds `oidc:yon-admins` to cluster-admin, and `charts/yon-project` binds `oidc:<platform>-{admin,member,viewer}` in each project. With [kubelogin](https://github.com/int128/kubelogin) installed (`kubectl krew install oidc-login`):
  ```sh
  kubectl config set-credentials server-oidc \
    --exec-api-version=client.authentication.k8s.io/v1 --exec-interactive-mode=IfAvailable \
    --exec-command=kubectl --exec-arg=oidc-login --exec-arg=get-token \
    --exec-arg=--oidc-issuer-url=https://keycloak.<domain>/realms/yon \
    --exec-arg=--oidc-client-id=kubernetes --exec-arg=--oidc-extra-scope=email
    # yon-ca: also --exec-arg=--certificate-authority=$YON_HOME/ca/ca.crt
  kubectl config set-context server-oidc --cluster=server --user=server-oidc
  kubectl --context server-oidc auth whoami     # browser login, then: oidc:<owner's email>, groups oidc:yon-admins
  ```
  The `server` context keeps k3s's admin certificate as break-glass. Keep it on your machine only.
- **Keycloak admin console** (`admin`, `grep KEYCLOAK_ADMIN_PASSWORD $YON_HOME/keycloak.env`). It answers only `admin-cidrs`; everyone else gets 403 on `/admin` and `/realms/master`. Over Tailscale, public DNS sends you to the public IP, so pin the name to the server's tailnet IP on your machine, then open `https://keycloak.<domain>/admin`:
  ```sh
  echo "$(tailscale ip -4 <vm>) keycloak.<domain>" | sudo tee -a /etc/hosts
  ```

## Deploying apps

Images are built on the server, whose registry takes pushes from its own builder only. So apps go in through the UI, at `https://yon.<domain>`; `yon add` and `yon new` on your machine are refused.

1. The first project, from the business's checkout: `yon project create <project>`. The UI's *New project* form works once one exists.
2. Deploy the app's GitHub repo into it from the UI. The Job commits to the business's repo and ArgoCD does the rest.
3. For a Keycloak login, add `auth: true` and the secret `OIDC_CLIENT_SECRET` to its `service.yaml`, push, then run `yon up` in the YON checkout, which registers it. Its pods wait for that. A service that already has a login needs the same `yon up` at each site it joins.

`yon deploy` and `yon rollback` ask the registry whether the image is there: run `kubectl --context server -n yon-system port-forward svc/yon-registry 5001:5000` beside them.

## What an app image needs

A deploy gives a service the host `<name>.<domain>` (`<project>-<svc>` for a project's service), over https. App namespaces enforce Pod Security `restricted`, so the chart gives every container (init containers, sidecars and jobs too) `runAsNonRoot`, uid/gid/fsGroup `65532`, no privilege escalation, no capabilities and the `RuntimeDefault` seccomp profile. A service's own `securityContext` (`service.pod` or a container's) wins, but must stay within `restricted`. What that means for an image:

- It must work as an arbitrary non-root uid: its files readable by any user, and anything it writes outside `/tmp` goes on a volume (fsGroup 65532 makes it writable). The `yon new` starter's images (numeric `USER`, root-owned read-only app files) already do.
- Railpack-built images (no Dockerfile) set no `USER` and run as root elsewhere; on a server they run as 65532, which works while the app only reads its own files under `/app`.
- Root filesystems stay writable (no `readOnlyRootFilesystem`), and an app that needs an added capability or a host path is refused.
- **An image that starts as root** (most ready-made ones) needs two switches in git: `rootImages: true` under `project:` in `project.yaml`, and `rootImage: true` under `service:` in `service.yaml`. The app then sees itself as root, but to the server it is an ordinary user with no rights, and it can only touch its own files. Without both, it is refused. Privileged containers, host paths and the host's network stay refused either way. Needs Linux 6.3 or newer (Ubuntu 24.04 has 6.8).

## Files on disk

A project asks for a disk by name and size in its `project.yaml`, and a service mounts it:

```yaml
project:                      # project.yaml
  volumes:
    uploads: { size: 5Gi }
service:                      # service.yaml
  volumes:
    uploads: { persistentVolumeClaim: { claimName: uploads } }
  deployment:
    containers:
      app:
        volumeMounts: [{ name: uploads, mountPath: /data }]
```

- It is always a new disk. A `path` (a folder on the host, for Kind and home clusters) is ignored here.
- The size isn't enforced, and can't be changed later: a full disk is the whole server's problem.
- Backed up every night, once [backups](../../docs/agents/server-backups.md) are on. Taking the disk out of `project.yaml` keeps it; deleting the project's namespace deletes it.
- An app with a disk runs as one copy, and stops for a moment on each deploy.

## Image clean-up

Old app images are cleaned nightly: the newest 5 tags per app and everything in use are kept. Deploys are refused for the few minutes it runs.

## Status

**Never run on a real machine, cloud or on-prem, and not ready for the internet yet.**

**Rehearsed** on 2026-12-18, before this profile was split from the cloud-only one it replaces (`rancher/k3s` v1.37.4 in Docker at 4 CPUs and 10 GB; domain `172.29.0.10.nip.io`, issuer `letsencrypt-staging`; no Tailscale):
- `yon up` ran to the end, with the kubeconfig fetched through an `ssh` stand-in;
- every ArgoCD app Synced/Healthy, except `yon-ui`, whose oauth2-proxy needs a trusted Keycloak cert, i.e. real ACME. With verification skipped by hand, it redirected to Keycloak's login page;
- the `yon-ui-build-<tag>` Job built into the in-cluster registry. `/admin` and `/realms/master` returned 403 from outside the allowlist;
- the starter's FastAPI backend ran with a YonPostgres DB under Pod Security restricted (a privileged pod was refused), and served `/api/visits` through the ingress;
- backups into a throwaway MinIO: archiving on, base backup, WAL and the encrypted secrets dump;
- realm sync: the owner was untouched and a drifted client was reset.

**Rehearsed on-prem** on 2026-12-29, following [On your own server](#on-your-own-server) from nothing (Ubuntu 24.04 with systemd and SSH in a privileged Docker container, 4 CPUs and 10 GB; k3s v1.37.4; issuer `yon-ca`, `admin-ssh`, `admin-cidrs`, no Tailscale; a throwaway https git server as the business's repo):
- `bootstrap.sh` by hand over SSH, then `yon up` to the end in 7 minutes. Every ArgoCD app got to Synced/Healthy without help; the YON UI took 5 minutes more (its login secret is now retried at once, which should shorten that);
- a service with a folder for this site ran and answered over HTTPS; one with only another site's folder didn't;
- the YON UI image built and pushed with buildkitd's certificates; the UI leads to Keycloak's login form (nobody logged in);
- from a pod in the business's project: no buildkitd, registry, database, API server, kubelet, SSH or LAN; 403 on Keycloak's admin pages; a privileged pod refused;
- the hostname rule warned about `keycloak.`, `yon.` and wildcard hosts; members could change Deployments, not Ingresses or Secrets;
- the image clean-up ran, kept the image in use and lifted its deploy block, and refused to run while nothing was listed as in use.

**Rehearsed as a second site** on 2026-12-30, from nothing in the same kind of container, with its own settings and keys but the same business repo (not at the same time as the first site):
- only the services with this site's folder ran;
- `owner` signed in with a password and TOTP, once for YON, ArgoCD and Grafana, as admin in each;
- a public GitHub repo deployed from the UI: built, pushed, committed to the business's repo for this site only, and served over HTTPS (the deploy Job used plain http for the throwaway git server, whose CA it doesn't trust);
- Traefik in place of ingress-nginx: from an app's pod, Keycloak's admin pages answered 403 to spoofed addresses, encoded and `..` paths, and 421 to another host's connection; requests stayed under a second while an app restarted.

**Rehearsed an upgrade and a lost server** on 2026-12-30, in the same kind of container, from v0.4.0 to the code of v0.5.0:
- the upgrade left the existing databases and secrets in place, and every ArgoCD app got to Synced/Healthy;
- apps with a disk, and one that starts as root, went in through git and ran. The root one couldn't mount anything, or reach the database, registry, build server, API server or kubelet;
- a service that asked for `grafana.<domain>` was refused;
- the server was destroyed and rebuilt from git, `$YON_HOME` and the bucket in 7 minutes. The database, app images and app disks came back by following the [restore guide](../../docs/agents/server-backups.md), and `owner` signed in with the same password and TOTP. Restoring apps' own secrets wasn't repeated.

**Only rendered or run against stand-ins by the tests**, never on a cluster:
- two servers up on one repo at the same time;
- `bootstrap.sh` as a cloud VM's user data;
- a login for a business's app;

**Never run at all:**
- real ACME (HTTP-01 needs public DNS and 80) and real DNS;
- Tailscale itself (join, SSH, TLS SAN on its IP);
- kubelogin against the apiserver;
- real Hetzner Object Storage;
- an arm64 machine (the image builds for arm64; nothing ran on one);
- a private business repo with its token, and a deploy from the UI into it through GitHub.

**Differences from Kind and k3s**, which still run ingress-nginx: request bodies aren't capped at 1 MB, but one that takes over 60 seconds to upload is cut off.

**Known gaps** (most also have a `shortcut:` comment in the code):
- Railpack images run as uid 65532. They work only if they never write outside `/tmp` or a volume. `readOnlyRootFilesystem` is off.
- Realm sync: an edit to an existing user (email, groups) is a console change.
- Turning backups on restarts yon-pg once: up to 3 minutes without databases.
- Apps deploy from the UI only, from GitHub repos, and a login needs an edit by hand ([Deploying apps](#deploying-apps)).
- On the first `yon up`, the YON UI comes up some minutes after it ends: ArgoCD has been retrying since before its login secret existed. It recovers by itself.
- A git server whose certificate a private CA signed: neither ArgoCD nor the UI's deploy Jobs trust it. For ArgoCD, add the CA to `argocd-tls-certs-cm` by hand (key: the git host's name); `yon up` itself needs it in the workstation's trust store.
