# 0004: Paste a repo link, get a running app; shown on a public demo

- Status: accepted
- Date: 2026-12-01

## Context

YON's aim is a simple way to deploy full-stack, scalable apps: Vercel's "paste a repo and it's live", but for backends, databases, workers and logins too, not only frontends. Today that path exists only for the operator:
- `yon add <git-url>` builds any repo (Dockerfile, Railpack, or a frontend + backend monorepo);
- the UI's New service form takes a repo URL, a Postgres toggle and secret values;
- only `yon-admins` may deploy.

The only running instance is the operator's own and private. AWS ([0003](0003-business-tenancy.md)) costs ~$200–250 a month per business before anyone uses it, and is deferred.

## Decision

### The product flow
Give YON a repo link (CLI or UI) and get a running app at its own URL. To run, an app needs one of two things:
- **API keys:** entered once as secrets (`--secret KEY`, or the UI form). They're stored through ExternalSecrets and never in git or the image.
- **Nothing, when its dependencies run on YON:** Postgres (`postgres: true`), login (`auth: true`), and a local model through the `ollama` alias for AI apps. "Bring your own key or run it locally" is a deploy-time choice, not a code change.

Secret keys and services are read from the repo where it says so, so the user is asked for less:
- `.env.example` keys become `--secret` prompts;
- a `compose.yaml` with `postgres` implies `postgres: true`.

### The demo instance
A second YON install on one **Hetzner Cloud VM**, separate from the homelab:
- **Size:** 8 GB RAM minimum, 16 GB comfortable, about €8–20 a month at 2026 prices.
- **Bring-up:** `yon up --target server` (the server profile, `clusters/server.yaml`, also used for business VMs under [0003](0003-business-tenancy.md)), with `YON_PLATFORM=demo` and a repo of its own for the example apps.
- **Shows:** the UI, two or three apps deployed from repo links (frontend + API + Postgres + login, one AI app on a small CPU model), and Grafana with traces through ingress → app → database.
- **Who can do what:** visitors log in as a read-only demo user and browse everything. Only the operator deploys. Self-serve deploys for outsiders wait for per-user projects with quotas and [0003](0003-business-tenancy.md)-grade isolation, because open deploys on a shared cluster get abused (crypto miners, phishing) within days.
- **Cost control:** billed hourly, so it can be stopped between showings. The repo plus a recorded demo video carry the portfolio when it's off.

### Before the demo goes public
1. Personal platforms move to a private repo. This one keeps the platform, the sandbox and the demo.
2. Public DNS and Let's Encrypt certificates through cert-manager's ACME issuer, replacing the local CA on the demo instance.
3. Keycloak on the demo:
   - self-registration off;
   - MFA for admins;
   - the demo user is in no group with write access (#153 scopes its reads).
4. The Hetzner firewall opens 80 and 443 only. SSH and the kube API are reachable over Tailscale only.
5. Default-deny egress for the demo apps, Pod Security `restricted`, and a node-level CPU and memory budget, so a demo app can't starve the platform.

## Consequences

- One codebase, two installs: the operator's own stays private, the demo is public and minimal.
- **Repo-link deploys become the main feature to polish:**
  - `.env.example` / compose detection;
  - clear build errors in the UI;
  - a deploy that shows its URL when done;
  - `yon new` templates that work on the demo's plain domain.
- **Not decided here:**
  - a domain name;
  - when outsiders get to deploy;
  - whether the demo builds in-cluster (today's BuildKit) or through GitHub Actions to GHCR (remediation Phase 3). In-cluster keeps it self-contained, so that's the default.
