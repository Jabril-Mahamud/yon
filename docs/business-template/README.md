# Business repo template

The smallest repo a business copies to run its own platform on its own cluster. The repo holds only that business's platform (projects, services, values). YON's charts come from the YON repo, at the release each server runs. One repo can serve several servers, each reading its own site's folders.

```
argocd/business.jsonnet               ← two ApplicationSets: business-projects, business-project-services
platforms/acme/projects/shop/
  project.yaml                        ← one project = one namespace (charts/yon-project)
  services/web/service.yaml           ← one service (charts/yon-service)
  services/web/local/values.yaml      ← the site `local`'s hosts and image refs; another server adds its own folder beside it
```

## Start a business repo

1. **Copy and rename.** Rename `platforms/acme` to the business's platform:
   ```sh
   cp -r docs/business-template ~/acme-platform && cd ~/acme-platform
   git init -b main && git add -A && git commit -m "feat: start acme platform"
   git remote add origin https://github.com/acme/platform.git && git push -u origin main
   ```
   `main` is the branch ArgoCD tracks and `yon add` pushes to. Delete the `shop` example once a real project exists. `argocd/business.jsonnet` needs no edits: each server passes it its own domain, issuer, site and release.
2. **Get a server.** Use YON's server profile ([`clusters/server`](../../clusters/server/README.md)), in the cloud or your own. Before `yon up --target server`, point it at this repo; for a private repo, add a token with read-only Contents on it:
   ```sh
   echo https://github.com/acme/platform.git > $YON_HOME/business-repo
   (umask 077; read -rsp 'repo token: ' T; printf %s "$T" > $YON_HOME/business-token)
   ```
   `yon up` then creates the ArgoCD repository secret and an Application `business` that syncs this repo's `argocd/` dir from `main`, so edits to it sync themselves. ArgoCD reads the charts from the YON repo, with `github-token` if that is private.
3. **Check.** `kubectl -n argocd get applications`: `business`, then `project-<project>` for every project and `<project>-<service>` for every service with this server's site folder.

## Add projects and services

Run the CLI from inside the business repo's `main` checkout (yon finds it by its `platforms/` directory). Point it at the business cluster with the `YON_HOME` its `yon up --target server` used. Use `--platform` on the first project; later commands find it:

```sh
export YON_HOME=~/.config/yon-acme   # the one yon up --target server used: context server, and its site
yon project create shop --platform acme
yon add https://github.com/acme/shop --project shop
```

What doesn't carry over from the YON repo:
- `--auth` (needs YON's `scripts/app-clients.sh`);
- `yon up`, `yon render` and `yon validate` (need YON's scripts and charts). Render by hand with `helm template` against a YON checkout at the pinned tag;
- builds push to `localhost:5001` unless `YON_PUSH_REGISTRY` names the business's registry.

## Upgrade YON

Charts, addons and the UI move together, one server at a time: [Releases](../../clusters/server/README.md#releases). Charts follow semver, so a major version of one means existing values changed: read YON's commit log for that chart first.

Project-less services (`platforms/<p>/services/`) are left out: one product per platform means a business's services live in its projects.
