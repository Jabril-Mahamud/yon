# 0001: YON, Platforms, Projects

- Status: accepted
- Date: 2026-11-10

## Context

YON grew five top-level ideas that overlapped: a root `platform.yaml` (the whole install), **tenants** (a namespace with quota and RBAC), **services**, **environments** and **deploys**. In practice:

- "Tenant" meant two things at once: who owns something, and one product's namespace. A business with two products had to be two unrelated tenants.
- "Platform" meant the whole install in `platform.yaml`, and also the per-tenant `tenants/<t>/platform.yaml`.
- Five operations services belonged to no tenant, and the UI listed them beside the apps.
- The one cross-product link was a hand-written network-policy hole in the other tenant.
- Builds ran in one in-cluster Job with no stages, and users had no observability of their own.

The goal: someone opening the repo for the first time can tell what each thing is, and each user gets one coherent space they can build out like a whole business's tech stack, and can leave easily.

## Decision

Four levels, one word each (see [GLOSSARY.md](../../GLOSSARY.md)):

1. **YON**: shared infrastructure run by the operator. ArgoCD, ingress, Keycloak, Postgres operator, registry, observability backends, cluster-wide policy, ops services. Configured in `yon.yaml` (renamed from the root `platform.yaml`).
2. **Platform**: one per user or business. Members and roles, budget, domain, secrets, add-ons, observability. The hard isolation boundary.
3. **Project**: one product in a platform. Exactly one namespace. Isolated by default, connectable within its platform.
4. **Service**: one deployable thing in a project, with **environments**, a **pipeline** and **deploys**.

### YON runs on itself
YON's own UI, dashboards and alerts live in a platform called `yon`, managed through the same UI, RBAC and observability as any user's platform. Whatever a user can't do to their platform, the operator can't do to `yon` through the UI either; operator powers come from the `yon-admins` role, not from special screens.

### Isolation
- **Between platforms:** no pod-to-pod traffic, ever. Only public URLs, like any customer.
- **Between projects of one platform:** denied by default. A service opts in with `connects: [<project>/<service>]`, and the chart renders a network policy for exactly that. Connecting across platforms is rejected at render time.
- **Inside a project:** open.

**Status (2026-12-16).** Enforced today:
- Secrets: `yon-secret-key-guard` admits an ExternalSecret only if every key starts with its own namespace, and denies `dataFrom`, so one project can't name another's key in the shared store.
- Network: ingress is default-deny per project. Egress is default-deny where `project.restrictEgress` is set: pods there reach DNS, platform-db, Tempo, the front door and public addresses, never another platform's pods or the LAN. Host ports only as `project.hostEgressPorts` lists them.
- Roles: Keycloak groups `<platform>-admin`, `-member`, `-viewer` get their platform's AppProject role and `admin`/`edit`/`view` in its namespaces; ArgoCD has no default role, so a login sees only its platform.

Accepted between platforms that trust each other, not for separate businesses ([0003](0003-business-tenancy.md)): one CloudNativePG cluster, one ClusterSecretStore, open egress unless `restrictEgress` is set. `connects:` is not built.

### RBAC
One role model everywhere: YON admin, platform admin, platform member, platform viewer, from Keycloak groups. Each role maps to Kubernetes RoleBindings in the platform's namespaces, an ArgoCD AppProject per platform, a Grafana organisation per platform, and the YON API's checks.

### Observability
The backends (Prometheus, Loki, Tempo, Grafana) are YON infrastructure: one copy, sized for the box. Each platform gets its own Grafana organisation whose data sources only see that platform's namespaces (a Loki tenant per platform; Prometheus through a label-enforcing proxy). Platform members manage their own dashboards and alerts there. `yon` is a platform like any other, with its own organisation.

Rejected: a full stack per platform. Too heavy for one machine, and it duplicates the same software N times.

### Pipelines
GitHub Actions in the app's own repo: build, test, push the image to GitHub's registry (GHCR), then deploy through the YON API with a per-project deploy token. Promotion between environments uses GitHub environments (with approvals where wanted). YON shows workflow runs next to deploys, through the GitHub API.

Rejected: Tekton or Argo Workflows in-cluster. A second build system to run and learn, and it ties a user's CI to YON. The in-cluster BuildKit Job stays for `yon add` (first deploy of a repo with no workflow yet).

### Add-ons
Platforms can install **namespaced** add-ons only. Anything cluster-scoped (CRDs, webhooks, admission policies) is YON's, because one platform's cluster-wide object affects every other platform.

### Leaving YON
Everything a platform owns must be expressible without YON: service definitions are Helm values for a standard chart, images are in an OCI registry, databases are Postgres (`pg_dump`), dashboards and alerts are JSON/YAML, pipelines are plain GitHub Actions. `yon export <platform>` writes a git repo plus a data bundle that runs on any Kubernetes with ArgoCD or Helm. The one YON-specific object, the `YonPostgres` claim, exports as a plain CloudNativePG `Cluster`.

Rule that follows: never add a YON-only resource inside a platform without an export path.

### Naming
Everything is renamed so the words above are the only words: `tenant` disappears from folders, labels, chart names, CLI commands, API routes and Go types. No aliases left behind once the migration is done.

## Consequences

- Big rename (about 90 files mention "tenant"). Done in phases, each one live-safe (see the plan).
- Renaming ArgoCD Applications deletes and recreates them; with auto-prune on, that would delete their resources, including YonPostgres databases. Every phase that changes an Application's name must orphan first (`preserveResourcesOnDeletion` on the ApplicationSet, or keep the old names).
- The hand-written network-policy hole becomes a declared `connects:` entry.
- Images move from the local registry to GHCR for apps with a pipeline; nodes need internet to pull, and private images need a pull secret per project.
- Grafana organisations and per-platform Loki tenancy are new moving parts. A platform's dashboards in its own organisation are copies: edits made there are lost when Grafana restarts.
