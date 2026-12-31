# YON

[![ci](https://github.com/Jabril-Mahamud/yon/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/Jabril-Mahamud/yon/actions/workflows/ci.yml)

Self-hosted platform for deploying full-stack apps: like Vercel, but for backends, databases, workers and logins too, not just frontends.

Paste a repo link (CLI or UI), or let it scaffold one: it builds, ships, routes, and provisions a database. Apps that need API keys get them as secrets; apps that can run on what YON hosts (Postgres, Keycloak login, a local model) need nothing. Every change is a git commit that ArgoCD syncs, so the repo is the whole state of the platform: services, projects, secrets wiring, alerts. Drive it from the CLI or the web UI.

![The services page of a fresh sandbox: each app with its health, project and environment](docs/images/services.png)

![How YON works in nine steps: yon add clones the app's repo, BuildKit builds an image and pushes it to the registry, the new tag is committed to the config repo, ArgoCD fetches Git and applies the change to Kubernetes, and the node pulls the image and starts the pod. Crossplane creates its database, External Secrets its secrets, and the ingress its address.](docs/images/how-it-works.svg)

## Status

A personal project, developed in the open.

- **Kind sandbox** (your machine): the place to try it. Follow the quick start.
- **[k3s](docs/k3s.md)** (an always-on machine at home): in daily use by the author.
- **[Server](clusters/server/README.md)** (a business's own YON on one Ubuntu machine: [in the cloud](clusters/server/README.md#in-the-cloud), [on-prem](clusters/server/README.md#on-your-own-server) or [both](clusters/server/README.md#both-hybrid)): two sites of one business were each rehearsed locally, one at a time. Never run on a real machine, and **not ready for the internet** yet.
- ingress-nginx, which routes traffic on Kind and k3s, is archived upstream and gets no more fixes. Servers run Traefik instead.

## Quick start

You need:
- about 8 GB of free RAM, and ports 443 (on 127.0.0.1) and 8080 free;
- Docker with buildx, [kind](https://kind.sigs.k8s.io/), kubectl, helm, Go, git, jq and openssl;
- the Python [yq](https://github.com/kislyuk/yq) (`pip install yq`), not the Go one of the same name;
- [mise](https://mise.jdx.dev/) for the rest: `mise install` in the checkout gets railpack (builds apps without a Dockerfile) and the test tools.

**1. Fork this repo and clone your fork.** YON saves every deploy as a commit, and ArgoCD reads it back from GitHub, so it needs a repo you can push to. A fork of a public repo is public too: your services and hostnames will be visible, secrets won't (they stay in the cluster).

**2. Point it at your fork, and start it.**

```bash
scripts/use-fork.sh                       # rewrites the repo URL in the manifests
git commit -am "chore: use my fork" && git push origin main
go build -o bin/yon ./cmd/yon/ && export PATH="$PWD/bin:$PATH"
yon up
```

`yon up` ends by printing the logins. The apps keep syncing for a few minutes after that: `kubectl -n argocd get applications -w`.

**3. Deploy something.**

```bash
yon new hello        # writes a FastAPI + Next.js + Postgres app to ../hello and deploys it
yon status hello     # sync, health and URL
```

ArgoCD checks your repo every three minutes, so `yon status` can take that long to show a new service.

It's at `https://hello.yon.localhost`, and YON's own UI at `https://yon.yon.localhost` (user `owner`). Certificates come from a local CA that `yon up` creates once in `~/.config/yon/ca`. Trust it once:

```bash
sudo trust anchor --store ~/.config/yon/ca/ca.crt   # Arch/Fedora; Debian: update-ca-certificates
```

`yon down` deletes the cluster. Built images and logins survive it.

**A private copy instead of a fork** also needs a [fine-grained token](https://github.com/settings/personal-access-tokens/new) for ArgoCD (only that repo, Contents read-only), saved before `yon up`. Input is hidden:

```bash
(umask 077; mkdir -p ~/.config/yon && read -rsp 'token: ' T && printf %s "$T" > ~/.config/yon/github-token)
```

## Commands

```bash
yon add <repo>            # deploy any repo or GitHub starter, Dockerfile optional
yon status [service]      # services per env: sync, health, tag, URL, attention flags (+ pods)
yon project create <name> # isolated namespace + kubeconfig (Keycloak login)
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

## How it works

1. `yon add` (CLI, or a deploy from the UI, which runs the same command in a Job and is the only way on a server) builds the image, pushes it to the local registry (`localhost:5001`, tagged with the source's commit sha) and pushes the service to the `main` branch of this repo: `platforms/sandbox/services/<name>/` on the Kind sandbox, the project's own platform on k3s (plain http on `<name>.home`, no `--auth`)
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

`--auth` (`auth: true`, the default for `yon new`; Kind only, [by hand](clusters/server/README.md#deploying-apps) on a server) registers a Keycloak client for the service and injects `OIDC_ISSUER`, `OIDC_CLIENT_ID` and `OIDC_CLIENT_SECRET`. The app validates tokens itself; YON only hands it the config. Keycloak keeps clients in Postgres; `yon up` re-creates any that are missing.

Rerunning `yon add` on an existing service rebuilds it; if the source moved, the new tag is committed to `main` and ArgoCD rolls the pods. The registry outlives the cluster, so after `yon down` / `up` a rerun is only needed to re-enter `--secret` values.

## UI

`https://yon.home` on k3s (`https://yon.yon.localhost` on the Kind sandbox): every service with its environments, health, tags and URLs, every scheduled job and how its last run went, and deploys from the browser. Log in with Keycloak; users see the platforms their `<platform>-viewer`, `-member` or `-admin` group gives them, members and admins deploy into their platform's projects, and `yon-admins` see and deploy everything. It's `yon serve` behind oauth2-proxy (`addons/yon-system/yon-ui/`); deploys run as Jobs in `yon-system` and need the write-scoped push token (`~/.config/yon/github-push-token`, Contents read/write, only the repo that holds your platforms: on a server the business's own) at `yon up`. Without it the UI is read-only.

## Platforms and projects

A platform is one user's or business's space; a project is one product inside it, with its own namespace, RBAC, quota and network policies on the shared cluster. The repo mirrors that: `platforms/<platform>/projects/<project>/project.yaml`, its services under `services/<svc>/`. See `GLOSSARY.md`.

On k3s every platform but `sandbox` syncs, so ArgoCD picks up a new platform by itself, though for members other than `yon-admins` you still add its Keycloak groups, and its own Grafana organisation if it should have one: `yon project create <project> --platform <platform>` writes it, and `yon add --project <project>` finds the project's platform by itself (`--platform` overrides; a new project gets a platform of its own, named after it). Kind syncs `sandbox` only and refuses `--platform`. A service's host is `<project>-<svc>.home`, or `<project>.home` when the service is named after its project (`platforms/shop/projects/shop/services/shop` is `shop.home`); images, secrets and databases keep the full `<project>-<svc>` id.

## Sign-in

One identity for everything: Keycloak at `https://keycloak.yon.localhost` (realm `yon`). `yon up` creates the user `owner` (plus the fixtures `alice` and `bob` on the Kind sandbox only); the password is `YON_USER_PASSWORD` in `~/.config/yon/keycloak.env`. Keycloak groups decide what you get:

| Group | kubectl | ArgoCD (`https://argocd.yon.localhost`) | Grafana (`https://grafana.yon.localhost`) |
|:--|:--|:--|:--|
| `yon-admins` | cluster-admin | admin | Admin |
| `<platform>-admin`, `-member`, `-viewer` | `admin`, workloads and their config, or read-only in the platform's projects | that platform's apps, where its projects have an AppProject (`argoProject`) | signs in, sees nothing until the install maps the group to an organisation |
| `<project>` (e.g. `team-alpha`) | workloads and their config in that namespace | nothing | no access |

Add someone to a team by adding them to the Keycloak group (create a platform's groups in the Keycloak console first; the sandbox has only the two `team-*` ones). Nothing in the cluster changes.

There are three different passwords, one per login:

| Login | Where | User | Password |
|:--|:--|:--|:--|
| Keycloak users (use this) | ArgoCD and Grafana: the **Keycloak** button, not the username/password form | `owner` (Kind: also `alice`, `bob`) | `grep YON_USER_PASSWORD ~/.config/yon/keycloak.env` |
| ArgoCD break-glass | ArgoCD's username/password form (only accepts `admin`) | `admin` | `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' \| base64 -d` |
| Keycloak console | `https://keycloak.yon.localhost/admin` | `admin` | `grep KEYCLOAK_ADMIN_PASSWORD ~/.config/yon/keycloak.env` |

ArgoCD is up minutes before the ingress and Keycloak are. To watch the first sync, `kubectl -n argocd port-forward svc/argocd-server 8090:80` and open `http://localhost:8090` as break-glass `admin` (the Keycloak button redirects to the ingress host, so it doesn't work there).

```bash
yon project create team-alpha                # pushes platforms/sandbox/projects/team-alpha/ (k3s: platforms/team-alpha/, or --platform <p>), writes team-alpha.kubeconfig
export KUBECONFIG=$PWD/team-alpha.kubeconfig   # logs in via Keycloak (kubelogin); edit rights in team-alpha only
```

Project services live in `platforms/<platform>/projects/<project>/services/<svc>/` (same `service.yaml` + `local/values.yaml` as platform services; on a server the folder is its [site](clusters/server/README.md#both-hybrid)'s) and deploy into the project's namespace. Quota defaults are in `charts/yon-project/values.yaml`; override any key under `project.quota` in the project's `project.yaml`.

## Stack

- **ArgoCD**: GitOps sync
- **Crossplane + provider-sql**: per-service Postgres through a `YonPostgres` claim (XRD + Composition, CNPG behind it)
- **CloudNativePG**: in-cluster Postgres
- **cert-manager**: TLS for every Ingress from the local CA, or Let's Encrypt on a server
- **ExternalSecrets** + **Reloader**: secrets, with restarts on change
- **ingress-nginx** (Traefik on a server): routing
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

## Security

Report vulnerabilities privately: [SECURITY.md](SECURITY.md).

## License

Copyright 2026 Jabril Mahamud. [Apache 2.0](LICENSE).
