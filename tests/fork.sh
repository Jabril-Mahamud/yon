#!/usr/bin/env bash
set -euo pipefail
# scripts/use-fork.sh, and kind-up.sh's bring-up with and without a GitHub token.
# Runs both for real in a throwaway clone, with every cluster tool faked on PATH:
# it never reaches a cluster or the network.
cd "$(dirname "$0")/.."

FAILED=0
ok() { # description command...
  if "${@:2}" >/dev/null 2>&1; then echo "ok   $1"; else echo "FAIL $1"; FAILED=1; fi
}
no() { ! "$@"; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/src" "$T/bin"
git ls-files -z --cached --others --exclude-standard | xargs -0 cp --parents -t "$T/src"
cd "$T/src"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
git init -q -b main . && git config user.name t && git config user.email t@example.com
git add -A && git commit -qm init

UPSTREAM=$(sed -n 's/^ *repoURL: //p' clusters/kind.yaml)
ok "no origin is refused" no scripts/use-fork.sh --url
git remote add origin "$UPSTREAM"
url() { git remote set-url origin "$1"; [ "$(scripts/use-fork.sh --url)" = "$2" ]; }
W=https://github.com/acme/yon.git
ok "https origin"                     url https://github.com/acme/yon.git $W
ok "https origin without .git"        url https://github.com/acme/yon $W
ok "scp-style ssh origin"             url git@github.com:acme/yon.git $W
ok "ssh:// origin"                    url ssh://git@github.com/acme/yon.git $W
ok "ssh:// origin with a port"        url ssh://git@github.com:22/acme/yon.git $W
ok "a token in origin is dropped"     url https://x:SECRET@github.com/acme/yon.git $W
ok "http host with a port is kept"    url http://localhost:3000/acme/yon.git http://localhost:3000/acme/yon.git
ok "a local path is refused"          no url /srv/yon.git /srv/yon.git
ok "sed and YAML characters refused"  no url 'https://h/a|b&c' 'https://h/a|b&c.git'

git remote set-url origin "$UPSTREAM"
scripts/use-fork.sh >/dev/null
ok "upstream's own checkout: nothing to rewrite" git diff --quiet
git remote set-url origin git@github.com:acme/yon.git
scripts/use-fork.sh >/dev/null
ok "no manifest Kind syncs still names upstream" no grep -rqF "$UPSTREAM" addons clusters/kind.yaml
ok "every one of them names the fork" [ "$(grep -rhF $W addons clusters/kind.yaml | wc -l)" = "$(git grep -hF "$UPSTREAM" HEAD -- addons clusters/kind.yaml | wc -l)" ]
ok "server, charts and the business template keep reading upstream" git diff --quiet -- charts clusters/server.yaml clusters/server docs
ok "still valid YAML" yq . clusters/kind.yaml addons/services.yaml addons/yon-system/yon-ui.yaml
BEFORE=$(git diff | sha1sum); scripts/use-fork.sh >/dev/null
ok "a second run changes nothing" [ "$BEFORE" = "$(git diff | sha1sum)" ]

# The bring-up. A bare repo stands in for the fork's pushed main (the fake git
# fetches from it; insteadOf would also change what get-url reports), and
# the fakes log what they were asked to do. kubectl's stdin is what gets applied.
git init -q --bare "$T/fork.git"
git remote set-url origin $W
export LOG=$T/log
cat > "$T/bin/kubectl" <<'SH'
#!/bin/sh
echo "kubectl $*" >> "$LOG"
case "$*" in
  *"-f -"*) cat >> "$LOG" ;;
  *"get svc ingress-nginx-controller"*) echo 10.0.0.1 ;;
esac
SH
cat > "$T/bin/git" <<SH
#!/bin/sh
[ "\$1" != fetch ] || exec $(command -v git) fetch -q "$T/fork.git" main
exec $(command -v git) "\$@"
SH
for t in docker kind helm; do printf '#!/bin/sh\necho "%s $*" >> "$LOG"\n' $t > "$T/bin/$t"; done
printf '#!/bin/sh\n' > "$T/bin/sleep"
chmod +x "$T"/bin/*
# app-clients.sh talks to a live Keycloak: not what this tests
printf '#!/bin/sh\n' > scripts/app-clients.sh
export PATH=$T/bin:$PATH YON_HOME=$T/yon
mkdir "$YON_HOME"
up() { : > "$LOG"; timeout 60 bash scripts/kind-up.sh > "$T/out" 2>&1; }

git push -q "$T/fork.git" HEAD:main
ok "yon up stops when the pushed main still names upstream" no up
ok "... naming the script to run" grep -q scripts/use-fork.sh "$T/out"
ok "... before touching docker or the cluster" [ ! -s "$LOG" ]
git add addons clusters && git commit -qm "chore: use my fork" && git push -q "$T/fork.git" HEAD:main

ok "yon up without a token finishes" up
ok "... the root app reads the fork" grep -q "repoURL: $W" "$LOG"
ok "... after Prometheus' resource types, which most addons need" \
  grep -q . <(awk '/^helm show crds kube-prometheus-stack .*--version [0-9]/ {c=NR} /^kind: Application/ {r=NR} END {if (c && r && c < r) print "ordered"}' "$LOG")
ok "... with no repo credentials" no grep -q 'secret-type: repo-creds' "$LOG"
ok "... and drops ones left by an earlier token" grep -q 'delete secret yon-repo-creds' "$LOG"
ok "... and builds the UI image the manifests name" \
  grep -q -- "-t $(yq -r .service.deployment.containers.api.image.ref addons/yon-system/yon-ui/local/values.yaml) --push" "$LOG"
echo tok-SECRET > "$YON_HOME/github-token"
ok "yon up with a token finishes" up
ok "... credentials cover origin's owner only" grep -qx '  url: https://github.com/acme' "$LOG"
ok "... carry the token" grep -q 'password: "tok-SECRET"' "$LOG"
ok "... which is never printed or put in an argument" no grep -q SECRET "$T/out" <(grep -E '^(kubectl|docker|kind|helm) ' "$LOG")
ok "k3s keeps its credentials when the token file is missing" \
  grep -qx 'elif \[ "$TARGET" != k3s \]; then' scripts/kind-up.sh

exit $FAILED
