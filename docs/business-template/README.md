# Business repo template

The repo a business needs to run YON on a server of its own ([`clusters/server`](../../clusters/server/README.md)). It holds only that business's platform (projects, services, values): YON itself, its charts included, comes from the YON repo at the release each server runs. One repo can serve several servers, each reading its own site's folders.

```
platforms/acme/projects/shop/
  project.yaml                        ← one project = one namespace (charts/yon-project)
  services/web/service.yaml           ← one service (charts/yon-service)
  services/web/local/values.yaml      ← the site `local`'s hosts and image refs; another server adds its own folder beside it
```

## Start a business repo

1. **Copy and rename.** Rename `platforms/acme` to the business's platform, the name its server gets as `platform`:
   ```sh
   cp -r docs/business-template ~/acme-platform && cd ~/acme-platform
   git init -b main && git add -A && git commit -m "feat: start acme platform"
   git remote add origin https://github.com/acme/platform.git && git push -u origin main
   ```
   `main` is the branch ArgoCD tracks and deploys push to. Delete the `shop` example once a real project exists.
2. **Get a server.** Use YON's server profile ([`clusters/server`](../../clusters/server/README.md)), in the cloud or your own. Before `yon up --target server`, which runs in a checkout of the YON repo, point it at this repo; for a private one, add a token with read-only Contents on it:
   ```sh
   echo https://github.com/acme/platform.git > $YON_HOME/repo
   (umask 077; read -rsp 'repo token: ' T; printf %s "$T" > $YON_HOME/repo-token)
   ```
   ArgoCD then reads `platforms/<platform>/` here from `main`, so a push is a deploy.
3. **Check.** `kubectl -n argocd get applications`: `project-<project>` for every project and `<project>-<service>` for every service with this server's site folder.

## Add projects and services

Run the CLI from inside this repo's `main` checkout, with the `YON_HOME` its `yon up --target server` used:

```sh
export YON_HOME=~/.config/yon-acme   # context server, and its site
yon project create shop
```

Then deploy apps into it from the server's UI: [Deploying apps](../../clusters/server/README.md#deploying-apps).

`yon render` and `yon validate` need YON's charts: `export YON_CHARTS=<YON checkout>/charts`, checked out at the server's release.

## Upgrade YON

Charts, addons and the UI move together, one server at a time: [Releases](../../clusters/server/README.md#releases). Charts follow semver, so a major version of one means existing values changed: read YON's commit log for that chart first.
