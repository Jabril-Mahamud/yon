#!/usr/bin/env bash
set -euo pipefail
# Point the Kind sandbox at your own fork: YON commits every deploy to the repo
# ArgoCD reads, so it has to be one you can push to. Rewrites the manifests to
# this checkout's origin; commit and push the result.
# --url only prints origin as the https URL the manifests use.
cd "$(dirname "$0")/.."

origin_url() {
  local url
  url=$(git remote get-url origin 2>/dev/null) || { echo "no git remote called origin: fork YON and clone your fork" >&2; return 1; }
  case $url in
    ssh://*) url=${url#ssh://}; url=${url#*@}; url=https://${url/:+([0-9])\//\/} ;;
    http://*|https://*)
      # A token in the remote (https://x:TOKEN@host/) must never reach a commit
      [[ $url =~ ^(https?://)([^/@]*@)?(.*)$ ]] && url=${BASH_REMATCH[1]}${BASH_REMATCH[3]} ;;
    *@*:*) url=${url#*@}; url=https://${url/://} ;;
  esac
  url=${url%/}; url=${url%.git}.git
  # Goes into sed and YAML below, so plain URL characters only
  [[ $url =~ ^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._~-]+)+$ ]] || { echo "origin is not a git host ArgoCD can read: $url" >&2; return 1; }
  printf '%s\n' "$url"
}

shopt -s extglob
TO=$(origin_url)
[ "${1:-}" != --url ] || { echo "$TO"; exit 0; }

FROM=$(sed -n 's/^ *repoURL: //p' clusters/kind.yaml)
[ "$FROM" != "$TO" ] || { echo "already on $TO"; exit 0; }
grep -rlF "$FROM" addons clusters/kind.yaml | xargs sed -i "s|${FROM//./\\.}|$TO|g"
cat <<EOT
$FROM -> $TO. Now push it, since ArgoCD reads the repo and not this checkout:
  git commit -am "chore: use my fork" && git push origin main
EOT
