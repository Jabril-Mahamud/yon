# Business repo template

The smallest repo a business copies to run its own platform on its own cluster. The repo holds only that business's platform (projects, services, values). YON's charts come from the YON repo at a pinned tag. The business cluster's ArgoCD reads this repo and those tags, and nothing of the homelab's platforms.

```
argocd/business.yaml                  ← two ApplicationSets: business-projects, business-project-services
platforms/acme/projects/shop/
  project.yaml                        ← one project = one namespace (charts/yon-project)
  services/web/service.yaml           ← one service (charts/yon-service)
  services/web/local/values.yaml      ← this cluster's hosts and image refs
```

## Start a business repo

1. **Copy and rename.** Replace `acme` with the business's platform name and `https://github.com/acme/platform.git` with its private repo:
   ```sh
   cp -r docs/business-template ~/acme-platform && cd ~/acme-platform
   git init -b main && git add -A && git commit -m "feat: start acme platform"
   git remote add origin https://github.com/acme/platform.git && git push -u origin main
   ```
   `main` is the branch ArgoCD tracks and `yon add` pushes to. Delete the `shop` example once a real project exists.
2. **Pin the charts.** In `argocd/business.yaml`, set the two `targetRevision`s to the newest `yon-project-v*` and `yon-service-v*` tags in the YON repo (`git ls-remote --tags https://github.com/Jabril-Mahamud/yon.git`). A tag exists only after the release to YON's `main` that carries that version.
3. **Get a cluster.** Use YON's cloud profile ([`clusters/cloud`](../../clusters/cloud/README.md)). Before `yon up --target cloud`, point it at this repo; for a private repo, add a token with read-only Contents on it:
   ```sh
   echo https://github.com/acme/platform.git > $YON_HOME/business-repo
   (umask 077; read -rsp 'repo token: ' T; printf %s "$T" > $YON_HOME/business-token)
   ```
   `yon up` then creates the ArgoCD repository secret and an Application `business` that syncs this repo's `argocd/` dir from `main`, so edits to `business.yaml` sync themselves. ArgoCD reads the YON repo (the charts) with the `github-token` that `yon up` already needs.
4. **Check.** `kubectl -n argocd get applications`: `business`, then `project-<project>` and `<project>-<service>` for every directory under `platforms/*/projects/`.

On a cluster without the cloud profile, make both repo secrets by hand (`argocd.argoproj.io/secret-type: repository`) and `kubectl apply -n argocd -f argocd/business.yaml`.

## Add projects and services

Run the CLI from inside the business repo's `main` checkout (yon finds it by its `platforms/` directory). Point it at the business cluster with the `YON_HOME` its `yon up --target cloud` used. The default one is the operator's homelab target. Use `--platform` on the first project; later commands find it:

```sh
export YON_HOME=~/.config/yon-acme   # the one yon up --target cloud used: context cloud
yon project create shop --platform acme
yon add https://github.com/acme/shop --project shop
```

What doesn't carry over from the YON repo:
- `--auth` (needs YON's `scripts/app-clients.sh`);
- `yon up`, `yon render` and `yon validate` (need YON's scripts and charts). Render by hand with `helm template` against a YON checkout at the pinned tag;
- builds push to `localhost:5001` unless `YON_PUSH_REGISTRY` names the business's registry.

## Upgrade YON's charts

Move a `targetRevision` to a newer tag and push. Charts follow semver: a patch or minor version is safe to take, and a major version means existing values changed, so read YON's commit log for that chart first.

Project-less services (`platforms/<p>/services/`) are left out: one product per platform means a business's services live in its projects.
