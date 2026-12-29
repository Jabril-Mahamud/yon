# 0003: Business platforms get their own AWS account

- Status: deferred (2026-12-01): the design to build when the first outside user or business arrives, not before. Until then YON runs shared platforms only.
- Date: 2026-12-01
- Amended 2026-12-18:
  - **Hetzner for now.** Each business gets its own Hetzner Cloud account and VM, running `yon up --target server` (`clusters/server.yaml`); the AWS layout below waits.
  - **Its own Keycloak.** Each business runs Keycloak in its own cluster (the cloud profile's realm: one owner, TOTP for every user, no self-registration), not a realm on the operator's Keycloak, which is Tailscale-only. That replaces "Identity" under "Shared on purpose".
  - The homelab stays separate and keeps its own profile.

## Context

[0001](0001-platform-model.md) made the **platform** the unit a user or business owns, and the hard isolation boundary. It enforces that boundary inside one shared cluster: namespaces, RBAC from Keycloak groups, quotas, ingress network policies, the `yon-project-guard` admission policy, and one shared copy of every backend.

That is enough between platforms that trust each other. It is not enough for separate businesses that must be **completely isolated and able to pass a security audit**: a shared cluster shares its kernel, database cluster, secret store, telemetry, image registry and builder. Each could be patched inside one cluster (gVisor, Loki tenants, per-namespace stores), but the result is many controls that must all hold at once. Auditors and customers expect a boundary they recognise.

## Decision

Two kinds of platform, with the same YON charts and CLI on both:

1. **Shared platforms** stay as 0001 describes: the operator's own, on one shared k3s. No change.
2. **Business platforms** each get **their own AWS account** in an AWS Organization run by the YON operator. The account is the isolation boundary; nothing inside YON is trusted to keep two businesses apart.

### One account per business platform
- **Organization layout:** a management account (billing and SSO only, no workloads), a log-archive account, and one workload account per business under a `businesses` OU. Service control policies on that OU deny leaving the org, disabling CloudTrail, GuardDuty or Config, and any region outside `eu-west-2`.
- **Network:** one VPC per account, private subnets for nodes, no peering or Transit Gateway between businesses. They reach each other only through public URLs, as 0001 already requires between platforms.
- **Cluster:** one per account.
  - It starts as **k3s on one EC2 instance**, about $50–70 a month, while a business is being set up or trialled.
  - It moves to **EKS** when the business pays, about $200–250 a month: AWS runs the control plane, which auditors prefer.
  - The YON chart and ArgoCD setup are identical on both, so the move is a redeploy, not a rewrite.
- **Data:** an RDS Postgres per business, KMS-encrypted with a key in its own account. `YonPostgres` claims resolve to it through Crossplane. The shared CloudNativePG cluster is homelab only.
- **Secrets:** AWS Secrets Manager in the business's account, read by a namespaced `SecretStore` with IRSA (or EC2 instance role on k3s). No ClusterSecretStore and no `yon-secrets` namespace on business clusters.
- **Images:** an ECR repository per service in the business's account, pushed by GitHub Actions through OIDC (Phase 3–4 of the remediation plan). No in-cluster BuildKit or registry on business clusters.
- **Telemetry:** stays in the business's account. Each cluster runs a small Prometheus, Loki and Tempo (single-binary sizes), with Grafana for its members.
  - OTel and Tempo stay the standard, so apps instrument the same way everywhere.
  - The operator reads it through a cross-account role, never by copying it out.
- **GitOps (pull model):** each business cluster runs its own ArgoCD, pulling only that business's own private repo. The YON charts come straight from the YON repo at the release tag its server runs, the values from the business repo (`docs/business-template`), through ArgoCD multi-source Applications (`clusters/server/addons/platform.jsonnet`; amended 2026-12-18 from OCI charts, which needed a registry for no gain over a tag).
  - No central ArgoCD holds credentials to every business cluster: compromising the operator's tooling doesn't hand over every business.
  - This also makes 0001's "Leaving YON" literal: the business already owns its account, repo, images and data.

### Shared on purpose
- **Identity:** the operator's Keycloak, one **realm per business**.
  - MFA (TOTP or WebAuthn) is required for every user.
  - The business cluster's apiserver and ArgoCD trust only that realm's issuer.
  - A realm is the standard multi-tenant boundary in Keycloak. If a business needs its own IdP, the realm brokers to it, and nothing else changes.
- **Operator access:** AWS IAM Identity Center from the management account, with a break-glass role per business account. Every use is logged to the log-archive account.

### Baseline in every business account (made by the account template)
- CloudTrail (organization trail into log-archive, object lock), GuardDuty, AWS Config with the CIS conformance pack, IAM Access Analyzer.
- Encryption at rest everywhere with the account's own KMS key: EBS, RDS, S3, EKS secrets envelope encryption.
- Kubernetes:
  - apiserver audit logging to CloudWatch;
  - Pod Security `restricted` enforced on every app namespace;
  - `yon-project-guard`;
  - default-deny ingress **and egress** network policies, with egress allowed only to declared destinations;
  - no privileged or hostPath workloads.
- Backups: RDS snapshots plus `pg_dump` to an S3 bucket with versioning and object lock, copied to a second region. A restore drill every quarter.

### Rejected
- **Namespace per business on one shared cluster (soft multi-tenancy).** Cheapest, but every shared part has to be closed by hand and kept closed, and the kernel is still shared. It isn't defensible to an auditor for unrelated businesses.
- **vcluster or Capsule on a shared cluster.** These separate the control plane, but nodes, kernel, CNI and storage are still shared. More moving parts without a boundary an auditor recognises.

## Consequences

- 0001's "Rejected: a full stack per platform" still holds for shared platforms on one machine. Business platforms do get a full stack, because it runs and is billed in their own account.
- **Cost per business**, at list prices:
  - k3s tier ~$50–70/month, EKS tier ~$200–250/month;
  - plus ~$10–20/month for the organization's shared log-archive and security services.
  - Templates are torn down when idle; nothing runs for a business that isn't live.
- **New work, in order:**
  1. an account and cluster template (Terraform for the AWS side, the existing charts for Kubernetes);
  2. ECR and GitHub OIDC builds (remediation Phase 3);
  3. RDS behind `YonPostgres`;
  4. per-cluster telemetry;
  5. a Keycloak realm per business with MFA;
  6. `yon platform create --business`, which creates the realm and account and bootstraps ArgoCD.
- Every business's platform lives in its own private repo, never in the public yon repo.
- **Answered 2026-12-01:**
  - **Compliance target:** none. YON aims to be a simple way to deploy full-stack, scalable apps (Vercel-like, beyond frontends), secure by default rather than certified. Revisit if a user asks for a certification.
  - **Whose AWS account:** the operator's organization, which bills the business.
