# YON

[![ci](https://github.com/Jabril-Mahamud/yon/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Jabril-Mahamud/yon/actions/workflows/ci.yml)

Self-hosted platform for deploying full-stack apps: like Vercel, but for backends, databases, workers and logins too, not just frontends.

Paste a repo link (CLI or UI), or let it scaffold one: it builds, ships, routes, and provisions a database. Apps that need API keys get them as secrets; apps that can run on what YON hosts (Postgres, Keycloak login, a local model) need nothing. Every change is a git commit that ArgoCD syncs, so the repo is the whole state of the platform: services, projects, secrets wiring, alerts. Drive it from the CLI or the web UI.

```mermaid
flowchart LR
  dev["yon add / yon new / UI"] -->|build + push image| reg["registry"]
  dev -->|commit service.yaml| git["git: main branch"]
  git --> argo["ArgoCD"]
  argo -->|charts/yon-service| app["Deployment, Ingress, TLS,<br/>Postgres claim, ExternalSecret"]
  reg --> app
```

It runs in three places: a Kind sandbox on your machine, one cloud VM ([Cloud](#cloud)), or the k3s on your own host ([k3s](#k3s)).

## Quick start

Needs Docker, kind, kubectl, helm, Go and [mise](https://mise.jdx.dev/) (`mise install` once for railpack, kuttl and kubeconform).

```bash
# Fork this repo and clone your fork: YON commits each deploy to it, and ArgoCD reads it.
# A fork of a public repo is public. For a private copy, save a read-only token too (below).
scripts/use-fork.sh && git commit -am "chore: use my fork" && git push origin main
go build -o bin/yon ./cmd/yon/
yon up                    # bring up the platform on the target cluster (`--target kind`, `k3s` or `cloud`; sticky)
yon new <name>            # scaffold a FastAPI + Next.js + Postgres app and deploy it
yon add <repo>            # deploy any repo or GitHub starter, Dockerfile optional
yon status [service]      # services per env: sync, health, tag, URL, attention flags (+ pods)
yon project create <name> # isolated namespace + kubeconfig (Keycloak login)
yon down                  # Kind sandbox: delete the cluster (refuses on k3s)
```

If your copy is private, ArgoCD needs a [fine-grained token](https://github.com/settings/personal-access-tokens/new) (only that repo, Contents read-only) before `yon up`. Input is hidden:

```bash
(umask 077; mkdir -p ~/.config/yon && read -rsp 'token: ' T && printf %s "$T" > ~/.config/yon/github-token)
```

Day two, all of it git commits to `main` that ArgoCD syncs:

```bash
yon secret set <svc> KEY  # value prompted (echo off) or YON_SECRET_KEY; list / rm show and drop keys, never values
yon history <svc>         # releases (image tags) from git, newest first
yon rollback <svc>        # back to the previous release; `yon deploy <svc> --tag <sha>` for any pushed tag
# a database for an existing service: `postgres: true` in its service.yaml, commit to main
yon render <svc>          # the manifests ArgoCD applies
yon validate              # lint + render every service in the repo
yon add <repo> --dry-run  # print the files YON would write
yon rm <svc>              # delete a service (workload + DB claim; data stays on yon-pg)
yon project list / rm     # projects, service counts, fullest quota
yon config set project <p> # default --project; YON_PROJECT works too. `-o json` on read commands
```

On k3s, apps are served at `http://<name>.home` (LAN names). On the Kind sandbox they're at `https://<name>.yon.localhost`, with certs from cert-manager signed by a local CA that `yon up` creates once in `~/.config/yon/ca` (plain `http://...:8080` redirects there). Trust it once:

```bash
curl --cacert ~/.config/yon/ca/ca.crt https://<name>.yon.localhost/
sudo trust anchor --store ~/.config/yon/ca/ca.crt   # system + browsers (Arch/Fedora; Debian: update-ca-certificates)
```

## How it works

1. `yon add` (CLI, or a deploy from the UI, which runs the same command in a Job) builds the image, pushes it to the local registry (`localhost:5001`, tagged with the source's commit sha) and pushes the service to the `main` branch of this repo: `platforms/sandbox/services/<name>/` on the Kind sandbox, the project's own platform on k3s (plain http on `<name>.home`, no `--auth`)
2. ArgoCD detects the change and syncs
3. The chart renders: Deployment, Service, Ingress, DB claim, ExternalSecret
4. Crossplane provisions a Postgres DB per service
5. ingress-nginx routes traffic to your app
6. Prometheus, Loki and Tempo behind Grafana give you metrics, logs and traces

## New apps

`yon new todo` writes a FastAPI + Next.js + Postgres starter to `../todo` (its own git repo), then deploys it with `yon add`. The backend serves `/api` and reads `DATABASE_URL`; the frontend calls `/api` on the same host, so there's nothing to configure.

## Any repo

`yon add <path-or-git-url> [--name N] [--postgres] [--auth] [--secret KEY ...] [--build-arg [component:]KEY=VALUE ...]`

- **Dockerfile at the root**: built as is.
- **No Dockerfile**: [Railpack](https://railpack.com/) detects the stack and start command (Node, Python, Go, ...). The container gets `PORT`.
- **Monorepo**: `frontend/` + `backend/` (or `apps/frontend` + `apps/backend`), each with a Dockerfile, become one service: frontend at `/`, backend at `/api`, same host. Frontends that bake the API URL in at build time get it with `--build-arg frontend:NEXT_PUBLIC_API_URL=/api`.

The repo can say what it needs, so a new service asks for less:
- **`compose.yaml` / `docker-compose.yml`** running the `postgres` image: the service gets a database, as with `--postgres`.
- **`.env.example` / `.env.sample`** (at the root and in each component): each key becomes an optional secret. Answer it (or set `YON_SECRET_<KEY>`), or leave it empty to skip. YON skips keys it provides itself (`PORT`, `DATABASE_URL`/`PG*` with a database, `OIDC_*` with `--auth`) and `NEXT_PUBLIC_*`, which are build args. `--secret` keys stay required.

Secrets are prompted and synced through ExternalSecrets. Services with `postgres: true` get `DATABASE_URL` plus the `PG*` vars; a container's own `env` in `service.yaml` overrides them by name and can use `$(PGUSER)` etc., e.g. for a `postgresql+asyncpg://` scheme.

`--auth` (`auth: true`, the default for `yon new`) registers a Keycloak client for the service and injects `OIDC_ISSUER`, `OIDC_CLIENT_ID` and `OIDC_CLIENT_SECRET`. The app validates tokens itself; YON only hands it the config. Keycloak keeps clients in Postgres; `yon up` re-creates any that are missing.

Rerunning `yon add` on an existing service rebuilds it; if the source moved, the new tag is committed to `main` and ArgoCD rolls the pods. The registry outlives the cluster, so after `yon down` / `up` a rerun is only needed to re-enter `--secret` values.

## UI

`https://yon.home` on k3s (`https://yon.yon.localhost` on the Kind sandbox): every service with its environments, health, tags and URLs, and deploys from the browser. Log in with Keycloak; users see the platforms their `<platform>-viewer`, `-member` or `-admin` group gives them, members and admins deploy into their platform's projects, and `yon-admins` see and deploy everything. It's `yon serve` behind oauth2-proxy (`addons/yon-system/yon-ui/`); deploys run as Jobs in `yon-system` and need the write-scoped push token (`~/.config/yon/github-push-token`, Contents read/write, only the repo that holds your platforms) at `yon up`. Without it the UI is read-only.

## k3s

For a machine that is always on: `yon up --target k3s` (sticky). The host's k3s config, addons and platforms live in a repo of their own; point `YON_HOMELAB` (or `~/.config/yon/homelab`) at its checkout. It needs `clusters/k3s.yaml`, `k3s.yaml` and `k3s-registries.yaml`, and reads these charts the way `docs/business-template` does. `--target kind` switches to the sandbox; only one runs at a time, since both want host 8080 (k3s also takes :80) and `127.0.0.1:443`, so stop k3s (`k3s-killall.sh`) before `yon up --target kind`, and `yon down` Kind before going back. `yon down` refuses on k3s (it's systemd's).

YON never runs sudo. On the first `yon up --target k3s` it prints what to run and exits; rerun it after each step:

1. Move any old data dir aside first: a fresh k3s on an existing `/var/lib/rancher/k3s` boots the old cluster state (`sudo mv /var/lib/rancher/k3s /var/lib/rancher/k3s.old`).
2. Install k3s (`curl -sfL https://get.k3s.io | sh -`), then the config yon prints: `k3s.yaml` (rendered to `~/.config/yon/k3s/config.yaml`) and `k3s-registries.yaml` into `/etc/rancher/k3s/`, then `sudo systemctl restart k3s`. YON merges `/etc/rancher/k3s/k3s.yaml` into `~/.kube/config` as context `k3s` (previous file kept as `config.bak`).
3. Once ingress-nginx is up (https on 8443, hostNetwork): `127.0.0.1 keycloak.yon.localhost` in `/etc/hosts`, and `443 -> 8443` redirects for `127.0.0.1` and the host's fixed `10.88.0.1` (a dummy interface) as a `*nat` block at the top of `/etc/ufw/before.rules` (yon up prints it), then `sudo ufw reload`. A reload can add the rules twice; harmless.

ufw's FORWARD policy must allow the pod and service CIDRs (`10.42.0.0/16`, `10.43.0.0/16`).

## Cloud

`yon up --target cloud` runs one business's YON on one VM (`clusters/cloud.yaml`): its domain from `YON_DOMAIN`, its one platform from `YON_PLATFORM` (env, or files of those names in `~/.config/yon`). `yon add` gives a service the host `<name>.<domain>`, with the same `<project>-<svc>` name a k3s service gets under `.home`, over https with a Let's Encrypt certificate. App namespaces enforce Pod Security `restricted`, so the chart gives every container (init containers, sidecars and jobs too) `runAsNonRoot`, uid/gid/fsGroup `65532`, no privilege escalation, no capabilities and the `RuntimeDefault` seccomp profile. A service's own `securityContext` (`service.pod` or a container's) wins, but must stay within `restricted`. What that means for an image:

- It must work as an arbitrary non-root uid: its files readable by any user, and anything it writes outside `/tmp` goes on a volume (fsGroup 65532 makes it writable). The `yon new` starter's images (numeric `USER`, root-owned read-only app files) already do.
- Railpack-built images (no Dockerfile) set no `USER` and run as root elsewhere; on cloud they run as 65532, which works while the app only reads its own files under `/app`.
- Root filesystems stay writable (no `readOnlyRootFilesystem`), and an app that needs root, a capability or a host path is refused.

## Platforms and projects

A platform is one user's or business's space; a project is one product inside it, with its own namespace, RBAC, quota and network policies on the shared cluster. The repo mirrors that: `platforms/<platform>/projects/<project>/project.yaml`, its services under `services/<svc>/`. See `GLOSSARY.md`.

On k3s every platform but `sandbox` syncs, so a new platform is just a directory: `yon project create <project> --platform <platform>` writes it, and `yon add --project <project>` finds the project's platform by itself (`--platform` overrides; a new project gets a platform of its own, named after it). Kind syncs `sandbox` only and refuses `--platform`. A service's host is `<project>-<svc>.home`, or `<project>.home` when the service is named after its project (`platforms/shop/projects/shop/services/shop` is `shop.home`); images, secrets and databases keep the full `<project>-<svc>` id.

## Sign-in

One identity for everything: Keycloak at `https://keycloak.yon.localhost` (realm `yon`). `yon up` creates the user `jabril` (plus the fixtures `alice` and `bob` on the Kind sandbox only); the password is `YON_USER_PASSWORD` in `~/.config/yon/keycloak.env`. Keycloak groups decide what you get:

| Group | kubectl | ArgoCD (`https://argocd.yon.localhost`) | Grafana (`https://grafana.yon.localhost`) |
|:--|:--|:--|:--|
| `yon-admins` | cluster-admin | admin | Admin |
| `<project>` (e.g. `team-alpha`) | `edit` in that namespace | read-only | Viewer |

Add someone to a team by adding them to the Keycloak group; nothing in the cluster changes.

There are three different passwords, one per login:

| Login | Where | User | Password |
|:--|:--|:--|:--|
| Keycloak users (use this) | ArgoCD and Grafana: the **Keycloak** button, not the username/password form | `jabril` (Kind: also `alice`, `bob`) | `grep YON_USER_PASSWORD ~/.config/yon/keycloak.env` |
| ArgoCD break-glass | ArgoCD's username/password form (only accepts `admin`) | `admin` | `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' \| base64 -d` |
| Keycloak console | `https://keycloak.yon.localhost/admin` | `admin` | `grep KEYCLOAK_ADMIN_PASSWORD ~/.config/yon/keycloak.env` |

ArgoCD is up minutes before the ingress and Keycloak are. To watch the first sync, `kubectl -n argocd port-forward svc/argocd-server 8090:80` and open `http://localhost:8090` as break-glass `admin` (the Keycloak button redirects to the ingress host, so it doesn't work there).

```bash
yon project create team-alpha                # pushes platforms/sandbox/projects/team-alpha/ (k3s: platforms/team-alpha/, or --platform <p>), writes team-alpha.kubeconfig
export KUBECONFIG=$PWD/team-alpha.kubeconfig   # logs in via Keycloak (kubelogin); edit rights in team-alpha only
```

Project services live in `platforms/<platform>/projects/<project>/services/<svc>/` (same `service.yaml` + `local/values.yaml` as platform services) and deploy into the project's namespace. Quota defaults are in `charts/yon-project/values.yaml`; override any key under `project.quota` in the project's `project.yaml`.

## Stack

- **ArgoCD**: GitOps sync
- **Crossplane + provider-sql**: per-service Postgres through a `YonPostgres` claim (XRD + Composition, CNPG behind it)
- **CloudNativePG**: in-cluster Postgres
- **cert-manager**: TLS for every Ingress from the local CA
- **ExternalSecrets** + **Reloader**: secrets, with restarts on change
- **ingress-nginx**: routing
- **kube-prometheus-stack**: metrics + dashboards
- **Loki** + **Alloy**: log aggregation
- **Tempo**: distributed tracing (apps get `OTEL_*` env injected)
- **Railpack**: builds repos without a Dockerfile

## Tests

```bash
for t in tests/*.sh; do [ "$t" = tests/e2e.sh ] || bash "$t"; done  # static: chart + addon assertions
(cd cmd/yon && go test ./...)                                      # CLI
tests/e2e.sh                                                         # kuttl: the full suite on the Kind sandbox
```

## Roadmap

- **Public demo**: a second install on a Hetzner VM with example apps and a read-only demo login ([ADR 0004](docs/adr/0004-public-demo-on-hetzner.md)).
- **Repo-link deploys for anyone**: secrets from `.env.example`, Postgres from compose, clear build errors; self-serve waits for per-user projects with quotas.
- **Businesses on YON**: each in its own AWS account, deferred until the first one ([ADR 0003](docs/adr/0003-business-tenancy.md)).

## License

Apache 2.0
