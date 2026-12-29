# 0002: Rename Notch to YON

- Status: accepted
- Date: 2026-11-12

## Context

"Notch" is the handle of Minecraft's creator, and his public statements are not something this project should carry. The name is also everywhere: about 1,900 occurrences in 190 files, and some of them are live identities on the homelab k3s, not text.

## Decision

The project becomes **YON** (Your Own Network). Prose says YON; identifiers say `yon` (CLI `yon`, module, image `localhost:5001/yon:<sha>`, `yon-*` names, `YON_*` env vars, `yon.home`, `yon.dev/*` labels).

The vocabulary from [0001](0001-platform-model.md) stays: the shared infrastructure level is renamed from Notch to YON, and the operator's own platform from `notch` to `yon`.

Rename in three tiers, smallest blast radius first:

1. **Text and build** (one PR, nothing stateful changes): GitHub repo, Go module and binary, UI title, README, GLOSSARY, ADRs, CLAUDE.md, comments, test names, scripts' messages.
2. **Live but mechanical** (each a planned k3s change): namespaces (`notch-system`, `notch-ui`, `notch-secrets`), `NOTCH_*` env vars, ArgoCD app and ApplicationSet names, `notch.home`, the image name, `scripts/release-ui.sh`'s anchor.
3. **Stateful** (one migration with a rollback, done with the retired "tenant" identities): the `NotchPostgres` XRD group and existing claims, the Keycloak realm `notch` (kept in Postgres; changes the issuer and every OIDC client), `notch-ca`, `notch.dev/*` labels, `$NOTCH_HOME` (`~/.config/notch`).

## Consequences

- Until tier 3 lands, old and new names coexist in live identities; GLOSSARY lists both.
- Tier 1 changes the GitHub URL: ArgoCD's `repoURL`s and the `notch-repo-creds` prefix must follow in the same change, or every app goes Unknown.
