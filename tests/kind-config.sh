#!/usr/bin/env bash
set -euo pipefail
# Static checks for kind.yaml and the registry wiring in kind-up.sh.
# Changing kind.yaml means recreating the cluster, so this pins what it must carry.
# Needs yq (the jq wrapper). Static only: never talks to a cluster.
cd "$(dirname "$0")/.."

FAILED=0
OUT=$(cat kind.yaml 2>/dev/null || true)
check() { # description jq-expr [yaml]
  if echo "${3:-$OUT}" | yq -e "$2" >/dev/null 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"; FAILED=1
  fi
}
grep_check() { # description pattern file
  if grep -qE -- "$2" "$3"; then echo "ok   $1"; else echo "FAIL $1"; FAILED=1; fi
}

NODE='.nodes[0]'
check "containerd reads registry hosts from certs.d" \
  '.containerdConfigPatches[0] | test("config_path = \"/etc/containerd/certs.d\"")'
check "host 8080 -> ingress http" \
  "$NODE.extraPortMappings | any(.containerPort == 80 and .hostPort == 8080)"
check "127.0.0.1:443 -> ingress https" \
  "$NODE.extraPortMappings | any(.containerPort == 443 and .hostPort == 443 and .listenAddress == \"127.0.0.1\")"
check "auth config dir mounted into the node" \
  "$NODE.extraMounts | any(.containerPath == \"/etc/yon/auth\" and (.hostPath | test(\"@YON_HOME@/auth\")))"

KUBEADM=$(echo "$OUT" | yq -r "$NODE.kubeadmConfigPatches[0]" 2>/dev/null || true)
check "apiserver reads a structured authentication config" \
  '.apiServer.extraArgs["authentication-config"] == "/etc/yon/auth/config.yaml"' "$KUBEADM"
check "apiserver pod mounts the auth dir" \
  '.apiServer.extraVolumes | any(.hostPath == "/etc/yon/auth" and .mountPath == "/etc/yon/auth")' "$KUBEADM"

grep_check "kind-up names the registry yon-registry" \
  '^REGISTRY=yon-registry$' scripts/kind-up.sh
grep_check "kind-up starts it on 127.0.0.1:5001" \
  'docker run .*-p 127\.0\.0\.1:5001:5000 .*--name "\$REGISTRY"' scripts/kind-up.sh
grep_check "kind-up joins the registry to the kind network" \
  'docker network connect kind "\$REGISTRY"' scripts/kind-up.sh
grep_check "kind-up maps localhost:5001 to yon-registry in the node" \
  'certs\.d/localhost:5001' scripts/kind-up.sh
grep_check "CLI pushes to the same registry" \
  'Registry = "localhost:5001"' cmd/yon/internal/image.go

# *.yon.localhost resolves to ::1 inside the cluster: pods and the apiserver
# would never reach the ingress (OIDC issuer, apps calling their own public URL).
grep_check "kind-up rewrites *.yon.localhost to the ingress controller in CoreDNS" \
  'rewrite name regex .*yon.*localhost.* ingress-nginx-controller\.ingress-nginx\.svc\.cluster\.local' scripts/kind-up.sh
grep_check "kind-up points the node (apiserver) at the ingress for keycloak.yon.localhost" \
  'keycloak\.yon\.localhost.*/etc/hosts|/etc/hosts.*keycloak\.yon\.localhost' scripts/kind-up.sh

# OIDC: kind-up writes the apiserver's JWT authenticator (reloaded live).
grep_check "apiserver trusts the Keycloak yon realm" \
  'url: https://keycloak\.\$DOMAIN/realms/yon' scripts/kind-up.sh
grep_check "Kind's and k3s's domain is yon.localhost (cloud sets its own)" '^DOMAIN=yon\.localhost$' scripts/kind-up.sh
grep_check "tokens must be for the kubernetes client" 'audiences: \[kubernetes\]' scripts/kind-up.sh
grep_check "users and groups get an oidc: prefix (can't collide with system:)" \
  'groups: \{ claim: groups, prefix: "oidc:" \}' scripts/kind-up.sh
grep_check "CA is written before the auth config that embeds it" \
  '.' <(awk '/ca\/ca\.crt" \]/ {ca=NR} /AuthenticationConfiguration/ {auth=NR} END {if (ca && auth && ca < auth) print "ordered"}' scripts/kind-up.sh)

# The YON repo is private: ArgoCD needs repo-creds before the root app syncs.
grep_check "kind-up writes an ArgoCD repo-creds secret" \
  'argocd\.argoproj\.io/secret-type: repo-creds' scripts/kind-up.sh
grep_check "repo-creds cover every repo under the GitHub account" \
  'url: https://github\.com/Jabril-Mahamud$' scripts/kind-up.sh
grep_check "token is read from \$YON_HOME/github-token" \
  '\$YON_HOME/github-token' scripts/kind-up.sh
grep_check "repo-creds are applied before the root app" \
  '.' <(awk '/secret-type: repo-creds/ {rc=NR} /"clusters\/\$TARGET\.yaml" \| kubectl apply -f -/ {root=NR} END {if (rc && root && rc < root) print "ordered"}' scripts/kind-up.sh)
if git grep -nqE 'github_pat_|ghp_' -- ':!tests/kind-config.sh'; then
  echo "FAIL no GitHub token committed"; FAILED=1
else
  echo "ok   no GitHub token committed"
fi
OUT=$(cat addons/oidc-rbac.yaml 2>/dev/null || true)
check "yon-admins group is cluster-admin" \
  '.kind == "ClusterRoleBinding" and .roleRef.name == "cluster-admin" and .subjects == [{"kind":"Group","name":"oidc:yon-admins","apiGroup":"rbac.authorization.k8s.io"}]'

exit $FAILED
