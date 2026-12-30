# Glossary

Read this first. Every doc, flag, label, folder and API in YON uses these words, and only these words. The reasoning is in [docs/adr/0001-platform-model.md](docs/adr/0001-platform-model.md).

```
YON                       shared infrastructure, run by the operator
└── Platform                one per user or business
    └── Project             one product
        └── Service         one deployable thing
            ├── Environment   dev (prod with the server target)
            └── Deploy        one release of a service
```

| Term | What it is | Where it lives | Example |
|---|---|---|---|
| **YON** | The shared infrastructure every platform runs on: ArgoCD, ingress, Keycloak, the Postgres operator, the image registry, the observability backends, cluster-wide policies and the ops services (backup, DNS, update checks, uptime). Run by the operator (the `yon-admins` group). YON runs on itself: its own UI and dashboards live in the `yon` platform. | `addons/`, `clusters/` | ingress-nginx, Keycloak |
| **Platform** | One user's or business's own space: members and their roles, a resource budget, a domain, shared secrets, its own add-ons and its own observability (dashboards, log views, alerts). Fully isolated from other platforms: they only reach each other through public URLs. | `platforms/<platform>/` | `acme`, `yon` |
| **Project** | One product inside a platform. Exactly one Kubernetes namespace, with its own quota, databases and services. Projects are isolated by default; a service can declare that it connects to a service in another project **of the same platform**. | `platforms/<platform>/projects/<project>/project.yaml` | `shop`, `blog` |
| **Service** | One deployable thing in a project: containers, a URL, environment variables, maybe a database. Rendered by `charts/yon-service`. | `…/projects/<project>/services/<service>/service.yaml` | `web`, `api`, `redis` |
| **Group** | A label inside a project that sorts its services by purpose (and can carry the project's privileged grant). Not a namespace: the project stays one namespace. | `service.group` in `service.yaml` | `workers` (ingest, resize) |
| **Environment** | One running copy of a service. Today there is one, `dev`: every cluster tracks the `main` branch, with image refs and hosts in `local/values.yaml`. | `…/services/<service>/local/values.yaml` | `dev` |
| **Deploy** | One release of a service into an environment: which image, who, when, whether it worked. Every pipeline run that deploys creates one; git history is the permanent record. | git log + the YON UI | `web` `c9de198` → dev |

## Planned (ADR 0001, 0003)

Words with a meaning already fixed but nothing shipped behind them yet. Don't read them as features.

| Term | What it will be | Where it will live | Example |
|---|---|---|---|
| **Pipeline** | How a service gets from a commit to running: build, test, push the image, deploy, promote. A GitHub Actions workflow in the app's own repo; YON shows its runs. | `.github/workflows/` in the app repo | build → deploy dev → promote prod |
| **Add-on** | Infrastructure installed into a platform for its own projects to use (a queue, a cache, an operator that only watches that platform), and the platform's own dashboards, alerts and RBAC. Namespaced only: anything cluster-wide belongs to YON. On k3s each `addons/` folder is one app. | `platforms/<platform>/addons/` | a shared Redis for one platform |
| **Connection** | A service's declared dependency on a service in another project of the same platform. YON turns it into a network policy that allows exactly that traffic. | `connects:` in `service.yaml` | `shop/web` → `blog/api` |
| **platform.yaml** | A platform's own file (members, budget, domain). Today a platform is just its `platforms/<platform>/` folder. | `platforms/<platform>/platform.yaml` | |
| **Business platform** | A platform for a business, in its own AWS account (own VPC, cluster, RDS, ECR, secrets, telemetry, Keycloak realm). The account is the isolation boundary ([ADR 0003](docs/adr/0003-business-tenancy.md)). The operator's own platforms stay shared on one cluster. | its own private repo | |

## Roles

| Role | Can |
|---|---|
| YON admin (`yon-admins`) | Everything, on every platform. Runs YON itself. |
| Platform admin | Manage the platform: members, budget, add-ons, projects, observability. |
| Platform member | Deploy and configure services in the platform's projects; edit its dashboards and alerts. |
| Platform viewer | Read everything in the platform, change nothing. |

The same roles apply everywhere: the YON UI and API, ArgoCD, Kubernetes RBAC and Grafana. Roles come from Keycloak groups. The groups are `yon-admins`, `<platform>-admin`, `<platform>-member` and `<platform>-viewer`, plus one per project (`edit` in its namespace only). Grafana needs a group-to-organisation mapping per install. Managing members, budgets and domains from the UI is planned (ADR 0001).

## Words we don't use

- **Tenant**: was the old name for what is now split into Platform (who owns it) and Project (one product). Gone from code, labels and folders.
- **Homelab** as a folder name: the k3s cluster runs platforms like any other cluster.
- **Notch**: the old name of YON ([ADR 0002](docs/adr/0002-rename-to-yon.md)). The rename finished 2026-11-15: no live identity keeps it.
