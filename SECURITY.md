# Security

Report a vulnerability privately through GitHub: **Security** tab, then **Report a vulnerability**. Please don't open a public issue for it.

Only the current `main` is maintained. This is a one-person project, so there is no promised response time.

Known limits are in the README's Status section. The server profile isn't ready for the internet yet.

## What YON trusts

- **People who can deploy.** A `<platform>-member` runs code of their choice on the cluster and its build service. They can read every secret their project's apps use, by starting a container with it. They can't change Ingresses, NetworkPolicies, Services or Secrets directly, but a `<platform>-admin` can. Give either group only to people you would give a shell.
- **Hostnames.** A project may serve `<project>.<domain>`, `<project>-<name>.<domain>` and the hosts its `project.yaml` lists ([`addons/host-guard.yaml`](addons/host-guard.yaml)). **For now this only warns**: until its bindings say `Deny`, a `<platform>-admin` can still serve any hostname, another team's or Grafana's included. Whoever can change `project.yaml` in git grants hosts, so review those changes.
- **The push token.** Deploy Jobs clone with it, so a deployer can build, and so read, any repo it can read. Make it a fine-grained token for the one repo that holds your platforms.
- **Platforms on one cluster share it**: the kernel, Postgres server, secret store and image registry. For people who don't trust each other, use a cluster each ([ADR 0003](docs/adr/0003-business-tenancy.md)).
