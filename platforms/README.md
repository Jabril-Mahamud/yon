# Platforms

`platforms/<platform>/` holds one user's or business's space (see `GLOSSARY.md`):

- `projects/<project>/project.yaml`: one namespace with its RBAC, quota and network policies (`charts/yon-project`)
- `projects/<project>/services/<svc>/`: `service.yaml` plus `local/values.yaml` (`charts/yon-service`)
- `services/<svc>/`: a service outside any project
- `addons/`: the platform's own dashboards, alerts and RBAC

Only `sandbox` lives here: the Kind sandbox's fixtures, and where `yon add` writes on Kind. Real platforms live in their owner's own repo, which reads these charts by version: start from `docs/business-template`.
