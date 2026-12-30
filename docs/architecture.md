# Architecture

How YON is put together: what runs where, how a change reaches the cluster, and the state that has to survive. Vocabulary (YON, platform, project, service, environment) is in `GLOSSARY.md`; the model behind it in [ADR 0001](adr/0001-platform-model.md).

## Layers

```mermaid
flowchart TB
  subgraph host["Host (one machine)"]
    k3s["k3s (systemd)<br/>data-dir /var/lib/rancher/k3s (NVMe)"]
    files["$YON_HOME = ~/.config/yon<br/>target, tokens, keycloak.env, auth/, ca/"]
  end
  subgraph yon["YON (shared infra, platform yon)"]
    argocd["ArgoCD"]
    addons["Addons<br/>ingress, cert-manager, Crossplane, CNPG,<br/>ExternalSecrets, Reloader, Keycloak,<br/>Prometheus/Grafana, Loki/Alloy, Tempo"]
    sys["yon-system: registry, buildkitd, deploy Jobs<br/>yon-ui: yon serve + oauth2-proxy"]
  end
  subgraph plat["Platforms"]
    shop["shop: project shop"]
    blog["blog: project blog"]
  end
  k3s --> argocd
  files -. "kind-up.sh reads" .-> argocd
  argocd --> addons --> sys
  argocd --> plat
```

- **Host**: a machine running k3s (`yon up --target k3s`, or a business's server with `--target server`), or Kind (`kind.yaml`) as the sandbox. YON never runs sudo: on k3s `scripts/kind-up.sh` compares the install's own k3s config with `/etc/rancher/k3s/` and prints what to install. Kind and k3s can't run at the same time on one host (both want 8080 and `127.0.0.1:443`).
- **YON**: everything under `addons/` (plus the server overlay `clusters/server/addons/`, or a k3s install's own), one ArgoCD Application per addon.
- **Platforms**: `platforms/<platform>/`: `sandbox` here, real ones in their owner's repo (`docs/business-template`). A project is one namespace with RBAC, quota, LimitRange and network policies (`charts/yon-project`); a service is one deployable (`charts/yon-service`).

## Bootstrap and GitOps

`yon up` runs `scripts/kind-up.sh`: registry, auth config, cluster, then ArgoCD via `helm upgrade` (`clusters/argocd-values.yaml`) and the root Applications. After that, git is the only way in.

```mermaid
flowchart LR
  ku["kind-up.sh"] -->|helm| argo["ArgoCD"]
  ku -->|kubectl apply| roots["root<br/>(clusters/*.yaml)"]
  roots --> addons["addons/*.yaml<br/>+ the cluster's overlay"]
  addons --> appsets["ApplicationSets"]
  appsets --> hp["projects<br/>platforms/*/projects/* -> yon-project"]
  appsets --> hs["project-services<br/>.../projects/*/services/* -> yon-service"]
  appsets --> hps["services<br/>platform services -> yon-service"]
```

- ArgoCD tracks `main` on Kind and k3s: a merge is live. A server reads YON's addons and charts at its release tag (`clusters/server/release`) and the business's `platforms/` from `main` of its own repo (`$YON_HOME/repo`), through ArgoCD multi-source apps.
- The roots and ArgoCD itself are not self-managed: changes to `clusters/*.yaml` or `argocd-values.yaml` go live through `yon up` (or the equivalent `kubectl apply` / `helm upgrade --reuse-values`).
- Addons are ordered by `argocd.argoproj.io/sync-wave` (under `metadata.annotations`):

| Wave | Addons |
|:--|:--|
| 0 | ingress-nginx (k3s: hostNetwork 80/8443, :8080 proxied) |
| 1 | cloudnative-pg, oidc-rbac, registry |
| 2 | cert-manager, crossplane, external-secrets, buildkitd |
| 3 | ClusterIssuer `yon-ca`, provider-sql, secret store, Reloader |
| 4-5 | kube-prometheus-stack, Loki, Tempo, Alloy |
| 6 | project guard, host guard (ValidatingAdmissionPolicies) |
| 7-9 | ApplicationSets (projects, services), yon-ui |

## Deploying a service

```mermaid
sequenceDiagram
  participant U as yon add / UI deploy Job
  participant B as buildkitd (127.0.0.1:1234)
  participant R as registry (127.0.0.1:5001)
  participant G as GitHub (main)
  participant A as ArgoCD
  participant K as k3s
  U->>B: build (Dockerfile or Railpack)
  B->>R: push localhost:5001/<img>:<commit sha>
  U->>G: commit service.yaml + values (new tag)
  A->>G: poll main
  A->>K: render yon-service: Deployment, Service, Ingress, DB claim, ExternalSecret
  K->>R: pull localhost:5001/... (containerd certs.d)
```

- Tags are commit shas and never reused; a rebuild commits a new tag.
- The UI (`yon serve` behind oauth2-proxy) runs the same flow as a Job in `yon-system`; the push token (`github-push-token`) is what makes it read/write. It commits to the repo holding the platforms: on a server the business's, never YON's.

## Request path

```mermaid
flowchart LR
  c["Browser / LAN / tailnet"] -->|":80, :8443 (:443 on loopback)"| ing["ingress-nginx (hostNetwork)"]
  ing -->|TLS from yon-ca| svc["Service -> pod"]
  pod["pods"] -->|"*.yon.localhost: CoreDNS rewrite"| ing
```

- Every Ingress gets TLS from the local CA (`yon-ca`, key in `~/.config/yon/ca`), except LAN hosts with `endpoints.internal.tls: false`.
- Services that clients reach by port use `hostPort`; the chart renders a `<svc>-host-ports` NetworkPolicy so the project's default-deny lets them in.

## Identity

One Keycloak, realm `yon`, issuer `https://keycloak.yon.localhost/realms/yon`. Roles come from groups only.

Keycloak has no fixed hostname: the issuer is the host a request came in on. An install can serve the realm on a second name (phones and LAN devices can't resolve `*.localhost`), but each client sticks to one issuer, since verifiers check `iss`.

| Consumer | How it trusts Keycloak |
|:--|:--|
| kube-apiserver | structured AuthenticationConfiguration (`$YON_HOME/auth/config.yaml`), `oidc:` prefix, reloaded live |
| ArgoCD | `oidc.config` in helm values; `g, yon-admins, role:admin` |
| Grafana | generic_oauth, group -> role map |
| UI | oauth2-proxy client `yon-ui` |
| Apps with `auth: true` | a client per service from `scripts/app-clients.sh`, secrets in `app-clients.env` |
| Apps without a login of their own | an oauth2-proxy `auth: true` service in front; app-clients.sh also keeps its cookie secret |

Keycloak keeps its realm in Postgres: `realm.yaml` only seeds an empty DB, `yon up` re-applies users, groups and clients. Break-glass: the k3s admin kubeconfig and ArgoCD's `admin`.

## Data

```mermaid
flowchart LR
  claim["YonPostgres claim<br/>(per service)"] --> xr["XYonPostgres<br/>Composition"]
  xr --> role["provider-sql Role<br/>(generates password)"]
  xr --> db["provider-sql Database"]
  role & db -->|ProviderConfig yon-shared-pg| pg[("CNPG yon-pg<br/>platform-db")]
  role -->|connection secret| sec["<svc>-db Secret -> Reloader restart"]
  pg -->|pg_dumpall| bk["backups"]
```

- One shared CNPG cluster; each service gets its own database and role, names via `crossplane.io/external-name`. Project services get a `<project>-` prefix (cluster-scoped names collide).
- App state outside Postgres is a volume, or a hostPath allowed per namespace by the guard (`yon.dev/host-paths`, `host-ports`, `privileged`).
- Secrets: `yon-secrets` namespace holds source secrets; ExternalSecrets copy listed keys into each namespace.

## Observability

Alloy (one Deployment) ships pod logs, Kubernetes events and the host's journal to Loki; Prometheus scrapes; Tempo takes OTLP traces (apps get `OTEL_*` env). Grafana fronts all three, plus provisioned alert rules . Platform alerts: `addons/infra/platform-alerts.yaml`; runbook `docs/agents/debugging-platform.md`.

A service's own Prometheus rules sit next to it as `service.alerts` (rendered into a PrometheusRule by `charts/yon-service`).

## Environments

One: every cluster tracks `main` (one branch since 2026-12).

## Constraints that shape it

- **Single node**: no HA; a restart takes everything down and back together.
- **The repo is the state**: every deploy is a commit, so each install needs a repo it can push to (`scripts/use-fork.sh`). ArgoCD reads a private one with a read-only PAT (`yon-repo-creds`; a server's business repo has its own, `platform-repo`).
