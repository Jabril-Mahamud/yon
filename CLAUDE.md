# YON — repo guidelines

## What this is
A self-hosted k8s deployment platform. Point it at a repo (or `yon new` one), it ships. Built on ArgoCD, Keycloak, cert-manager, Crossplane, CloudNativePG, ExternalSecrets, ingress-nginx, kube-prometheus-stack, Loki, Tempo, and Railpack. It runs on Kind (the sandbox), a business's own server, rented or on-prem (`--target server`), or the host's k3s (`--target k3s`).

## Vocabulary
Full list in `GLOSSARY.md`; decision in `docs/adr/0001-platform-model.md`.
- **YON** — the shared infra (`addons/`, `clusters/`); runs on itself as platform `yon`
- **Platform** — one user's or business's space (`platforms/<platform>/`)
- **Project** — one product = one namespace with RBAC, quotas, network policies (`platforms/<p>/projects/<project>/project.yaml`)
- **Service** — one deployable thing (`.../services/<name>/service.yaml`)
- **Environment** — deployment target. Today one, labelled `dev` in the UI (values in `local/values.yaml`)
- **Site** — one server's settings folder in the shared repo: `<service>/<site>/values.yaml`. A server runs only services that have its site's folder. `local` on Kind, k3s and by default
- **Addons** — YON infrastructure (ArgoCD, Crossplane, etc.)
- **Deployment flow** — feature branch → `main` (live)
- "Tenant" is retired: projects replaced tenants (ADR 0001)
- "Notch" is the old name of YON (`docs/adr/0002-rename-to-yon.md`, done 2026-11-15). Only ADR 0002 and the tests guarding against its return still say it

## Repo structure
```
clusters/kind.yaml            ← root app (tracks main), applied by kind-up.sh
clusters/server.yaml          ← server roots (one business's machine, yon up --target server): addons/ minus Kind's hosts, plus clusters/server/addons/
clusters/server/release       ← the one tag of this repo a server runs: charts, addons and the UI image. Cut each release with this file set to its own tag
clusters/server/addons/       ← server overlay: .jsonnet rewrite shared addons for the server's settings (domain, platform, site, issuer, admin-cidrs, release: extVars from kind-up), Traefik on the host network in place of ingress-nginx (same class and annotations), in-cluster registry, yon-ui (built by a Job on its buildkitd; deploy Jobs get YON_TARGET=server), enforced hardening (Pod Security restricted, restrictEgress, no guard grants).
clusters/server/README.md     ← the guide: cloud, on-prem, both. kind-up fills in clusters/server/bootstrap.sh (k3s with registry mirror and apiserver OIDC, Tailscale unless admin-ssh is set) and fetches the kubeconfig over SSH as context server
addons/                       ← one ArgoCD Application per addon, sync-waved
  services.yaml               ← ApplicationSet: platforms/sandbox/services/* → charts/yon-service
  projects.yaml               ← ApplicationSet: platforms/sandbox/projects/* → charts/yon-project
  project-services.yaml       ← ApplicationSet: platforms/sandbox/projects/*/services/* into the project ns
  yon-postgres/             ← YonPostgres XRD + CNPG Composition (services claim a DB)
  keycloak/                   ← OIDC provider: yon realm (groups, users, clients)
  project-guard.yaml          ← ValidatingAdmissionPolicy: hostPath/hostPort/privileged per project namespace grants
  host-guard.yaml             ← ValidatingAdmissionPolicy: the hostnames a namespace may serve (project.hosts, service.hosts)
  yon-system/               ← buildkitd + deploy Job RBAC, yon-ui (service.yaml, Kind's values, RBAC)
platforms/<platform>/         ← services/<svc>/ (service.yaml + local/values.yaml), projects/<project>/project.yaml (+ services/<svc>/), and addons/ (its own dashboards, alerts, RBAC: plain manifests)
  sandbox/                    ← Kind only (team-alpha/beta fixtures); yon add / project create write here on Kind
charts/yon-service/         ← renders a service (Deployment, Ingress, DB, ExternalSecret)
charts/yon-project/         ← renders a project (ns, RBAC, quota, netpol)
docs/business-template/      ← skeleton of a business's own repo: its platform. A server requires one (`$YON_HOME/repo`) and never reads platforms/ here
cmd/yon/                    ← the CLI (cobra); internal/templates/ = yon new starter
web/                          ← YON UI (React + Vite + TanStack Router/Query); builds into cmd/yon/internal/ui/dist, embedded by `yon serve`
scripts/kind-up.sh            ← cluster bring-up (yon up): registry, auth config, kind or k3s, ArgoCD
kind.yaml                     ← node config; changes mean recreating the cluster
clusters/argocd-values.yaml   ← ArgoCD bootstrap values (OIDC, RBAC, ingress), applied by kind-up
tests/*.sh                    ← static helm/yq assertions; tests/e2e/ = kuttl (live, Kind sandbox)
mise.toml                     ← railpack + kuttl versions
.claude/gotchas.md            ← what broke (gitignored)
```

## Workflow
- Feature branch → PR into `main` → merge only after CI is green. If the repo has CI (GitHub Actions check runs on the PR), **never merge until every check has passed**: wait for the checks, `gh pr checks <n>` must be all-pass, and a red or pending check blocks the merge. No admin override, no merge on a red build, no "tests pass locally, ship it". Kind and k3s track `main`, so a merge is live (servers run a release tag). Risky platform changes: try them on the Kind sandbox first.
- `main` is the only long-lived branch (since 2026-12): Kind and k3s track it, so a merge is live there; servers run `clusters/server/release`. Bots push deploy commits (`chore: deploy …`) straight to it.
- Charts are versioned (semver): any change under `charts/<chart>/` bumps its `Chart.yaml` `version` (`tests/chart-version.sh` fails otherwise; patch for fixes, minor for new values, major when existing values break). The release to `main` tags each new version `<chart>-v<version>` (`.github/workflows/chart-tags.yml`), which repos that follow a single chart pin; a server follows `clusters/server/release` instead. Never move a tag; by hand it is `git tag yon-service-v0.2.0 origin/main && git push origin yon-service-v0.2.0`
- Before merging: `tests/*.sh` (not `tests/e2e.sh`), `go test ./...` in `cmd/yon`; `tests/e2e.sh` runs the full suite on the Kind sandbox.

## Rules
- Conventional commits, imperative, lowercase: `feat: add kind-up script`
- No attribution trailers in commits or PRs
- One logical change per commit. No dumps.
- Tests first (TDD): write the test, watch it fail, implement.
- Gotchas go in `.claude/gotchas.md` the moment something breaks.
- Comment the WHY, not the WHAT.
- Kind is the sandbox: try an app (`yon add` on a branch) or a risky platform change (addons, charts, kind-up, RBAC) there before raising a PR. Cluster differences live in per-cluster values and overlays (`<site>/values.yaml`, `clusters/`), never hardcoded. A k3s install's config and platforms live in their own repo (`YON_HOMELAB`); a business's in a copy of `docs/business-template`.
- Use this vocabulary in all docs and code.

## v1 gotchas (bake these in, don't rediscover)
1. Sync-wave annotation at document root is silently pruned — must be under `metadata.annotations`
2. Roots need `directory.recurse: true` or subfolders never sync (still shows Synced)
3. Image `USER` must be numeric or `runAsNonRoot` gives `CreateContainerConfigError`
4. Crossplane managed resources need explicit `providerConfigRef`, else they wait for `default`
5. Use `xpkg.crossplane.io`, not `xpkg.upbound.io` (stale tags). Crossplane runs 2.x; our XRD, claims and provider-sql resources stay v1-style (legacy, still supported).
6. provider-sql wants `endpoint`, CNPG writes `host` — kind-up.sh puts `endpoint`/`port` in the superuser secret
7. `app.kubernetes.io.instance` stays out of selectors (ArgoCD overwrites; selectors immutable)
8. Containers are a map, not a list (Helm replaces lists)
9. Big CRDs need `ServerSideApply=true`
10. Container port names are pod-wide — two containers naming a port `http` collides
11. ArgoCD "Healthy" can mean "never applied" — check OutOfSync apps
12. Failed auto-sync isn't retried until revision changes — fix the spec AND hit Sync

## v2 gotchas
1. kuttl `script:` runs via `sh -c`: without `set -e` only the last line counts, and `! cmd` never trips `set -e`. Expected failures: `if cmd; then exit 1; fi`
2. Quota on `requests.*`/`limits.*` rejects pods without them: the project LimitRange fills defaults. Over-quota tests must set a limit too, or the LimitRange rejects first
3. Cluster-scoped names (Postgres databases/roles, provider-sql MRs, ArgoCD apps, yon-secrets source secrets) collide across projects: project services get a `<project>-` prefix (`yon.id`)
4. k8s only expands `$(VAR)` from env entries earlier in the list: platform env first, container env last, overriding by name (duplicates break SSA)
5. Images go to `yon-registry` (`localhost:5001`; docker on Kind, the `registry` addon on k3s) with commit-sha tags; a rebuild commits the new tag, never reuses one. Pods resolve `localhost:5001` via the node's `certs.d` hosts.toml (kind-up.sh), which containerd ignores without the `config_path` patch in kind.yaml
6. `pack` (buildpacks) can't export into Docker's containerd image store: Railpack + buildx instead
7. `go:embed` drops dotfiles without `all:`: `public/.gitkeep` vanishes and Next.js `COPY public` fails
8. SQLAlchemy 2.1 maps `postgresql://` to psycopg 3: templates install `psycopg[binary]`
9. The apiserver reads a structured AuthenticationConfiguration from `~/.config/yon/auth/config.yaml` (mounted by kind.yaml) and reloads it live: OIDC changes there, not in kind.yaml
10. Every service Ingress has TLS (except LAN hosts with `endpoints.internal.tls: false`), so ingress-nginx 308s `http://...:8080` to https: test with `curl --cacert ~/.config/yon/ca/ca.crt https://<host>/`, not plain http (`curl -sf` on a 308 passes vacuously)
11. Services get Postgres via a namespaced `YonPostgres` claim (addons/yon-postgres); composed names are generated, so `crossplane.io/external-name` carries the real DB/role name. A recreated `<service>-db` needs Reloader's `reloadOnCreate`, or pods keep a dead password
12. `*.yon.localhost` is `::1` off the host: kind-up rewrites it in CoreDNS (pods) and pins `keycloak.yon.localhost` in the node's /etc/hosts (apiserver). Docker resets /etc/hosts on start, so rerun `yon up` after the Kind node restarts. curl pins `*.localhost` to loopback itself: probe with `nslookup` + `--resolve`
13. Keycloak keeps its realm in Postgres (YonPostgres `keycloak` on yon-pg): `--import-realm` only seeds an empty DB, and realm.yaml edits apply on the next `yon up` (app-clients.sh overwrites its users, groups and clients; sessions end, app clients stay; deletions don't propagate). Users need fixed `id`s, or `sub` changes and Grafana can't match its users. Roles come from groups only (`oidc:` prefix on the apiserver)
15. A failing auto-sync retries the revision it started on, not the newest commit: a fix merged mid-retry waits for the retries to run out
16. ArgoCD reaches another Kind cluster by container name (`kind get kubeconfig --internal`), never via 127.0.0.1
17. ArgoCD reads the YON repo without credentials, or for a private one through the `yon-repo-creds` repo-creds secret (url prefix = `origin`'s owner) that kind-up writes from `$YON_HOME/github-token` (fine-grained PAT, Contents read-only, never in git). No token file = the secret is removed on Kind and servers, kept on k3s. A server's business repo has its own read token (`$YON_HOME/repo-token`, secret `platform-repo`); `github-push-token` writes to the repo holding platforms/, never this one there. On Kind the manifests must name `origin`: `scripts/use-fork.sh`, and kind-up checks the pushed `main`
18. Target lives in `$YON_HOME/target` (`kind`/`k3s`/`server`); CLI and scripts pick the kubectl context from it. `yon down` refuses on k3s (host's cluster). Kind and k3s can't run at once (8080, 127.0.0.1:443)
20. Keycloak has no fixed hostname (`KC_HOSTNAME_STRICT=false`): `iss` is the request's host. Host clients (apiserver, ArgoCD, Grafana, kubectl) use `keycloak.yon.localhost`; phone/LAN logins (oauth2-proxy) use `keycloak.home` (k3s Ingress: `/realms/yon` + `/resources` only). A refresh token only works at the host that issued it: never mix the two names in one client
21. Guard (root) and a k3s install's own apps (root-k3s) aren't wave-ordered across roots: check the binding exists before a project pod needs it
22. kubelet pulls images serially: one hung docker.io pull leaves every other pod in ContainerCreating. `docker exec yon-control-plane systemctl restart kubelet`
23. k3s's NetworkPolicy controller (kube-router) adds a new pod's IP to the allow ipsets a few seconds after it starts; until then a policy-guarded port REJECTs it ("Connection refused" to a live Service). One-shot Jobs that connect at once (chart `backoffLimit: 0`) fail outright, and Job retries don't help (new pod, new IP). Anything short-lived that reaches platform-db (`allow-db-clients`) waits first: `for i in $(seq 30); do pg_isready -q && break; sleep 2; done` (the pg-dump jobs)
## Reference
- Logins: three passwords, don't mix them up (all in README "Sign-in"):
  - Keycloak users `owner` (admin), `alice`, `bob`: `YON_USER_PASSWORD` in `~/.config/yon/keycloak.env`. In ArgoCD/Grafana they use the Keycloak button; ArgoCD's username/password form rejects them ("Invalid username or password")
  - ArgoCD break-glass `admin`: `argocd-initial-admin-secret` in the cluster, regenerated per cluster. The only login over the port-forward (`svc/argocd-server 8090:80`, plain http)
  - Keycloak console `admin`: `KEYCLOAK_ADMIN_PASSWORD` in `keycloak.env`. Not an ArgoCD password
  - `keycloak.env` is written only when the file is missing: rotating anything means deleting the whole file (all logins and client secrets change), then `yon down` + `yon up`. On k3s (no `yon down`) `yon up` re-applies the passwords and secrets, but the console `admin` password lives in the Keycloak DB from its first start: drop the `keycloak` database on yon-pg first, or the old one stays and app-clients.sh can't log in
- Goal: use the CLI like any customer: `yon new`, or `yon add` on any GitHub repo or starter. Dockerfile optional (Railpack builds the rest)

## Agent skills

### Issue tracker

GitHub Issues on `Jabril-Mahamud/yon` via `gh`. See `docs/agents/issue-tracker.md`.

### Triage labels

Default five: `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: root `GLOSSARY.md` + `docs/adr/` (created lazily). See `docs/agents/domain.md`.
