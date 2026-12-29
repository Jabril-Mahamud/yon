#!/usr/bin/env bash
set -euo pipefail
# docs/business-template: its ApplicationSets are valid, pin YON's charts by
# tag, and its example platform renders with them (with this tree's charts:
# the tag is cut at release). Needs helm and yq; kubeconform for the schema.
cd "$(dirname "$0")/.."

T=docs/business-template
SETS=$T/argocd/business.yaml
FAILED=0

check() { # description jq-expression input
  if echo "$3" | yq -s -e "$2" >/dev/null 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"; FAILED=1
  fi
}

if command -v kubeconform >/dev/null; then
  if out=$(kubeconform -strict -summary -schema-location default \
    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
    "$SETS" 2>&1); then
    echo "ok   ApplicationSets match the CRD schema"
  else
    echo "FAIL ApplicationSets schema"; echo "$out" | sed 's/^/     /'; FAILED=1
  fi
else
  echo "skip schema (needs kubeconform: mise install)"
fi

SETS_JSON=$(cat "$SETS")
check "two ApplicationSets, named apart from the cloud root's projects/project-services, multi-source, chart + values ref" \
  '[.[].metadata.name] == ["business-projects", "business-project-services"] and length == 2 and all(.[]; .spec.template.spec.sources | length == 2 and .[1].ref == "values")' "$SETS_JSON"
check "the chart comes from YON at a <chart>-v<semver> tag, never a branch" \
  'all(.[]; .spec.template.spec.sources[0] as $s | $s.repoURL == "https://github.com/Jabril-Mahamud/yon.git" and ($s.targetRevision | test("^" + ($s.path | ltrimstr("charts/")) + "-v[0-9]+\\.[0-9]+\\.[0-9]+$")))' \
  "$SETS_JSON"
check "values come only from the business repo (the values ref), never YON's" \
  'all(.[]; .spec.template.spec.sources[0].helm.valueFiles | all(startswith("$values/")))' "$SETS_JSON"

# Same parameters as business.yaml's projects set
OUT=$(helm template shop charts/yon-project -f $T/platforms/acme/projects/shop/project.yaml \
  --set argoProject=true --set platform=acme \
  --set 'sourceRepos[0]=https://github.com/Jabril-Mahamud/yon.git' \
  --set 'sourceRepos[1]=https://github.com/acme/platform.git')
check "example project's AppProject allows YON's charts and the business repo" \
  '.[] | select(.kind == "AppProject") | .spec.sourceRepos == ["https://github.com/Jabril-Mahamud/yon.git", "https://github.com/acme/platform.git"]' "$OUT"

check "projects: Pod Security restricted and no host grants, as the cloud root enforces" \
  '.[0].spec.template.spec.sources[0].helm | .valuesObject == {"podSecurity": "restricted", "project": {"privileged": false, "hostPaths": [], "hostPorts": []}} and (.parameters | index({"name": "project.volumes", "value": "null"}) != null)' "$SETS_JSON"
check "project-services: restricted, the cloud's Keycloak and Let's Encrypt" \
  '.[1].spec.template.spec.sources[0].helm | .valuesObject == {"podSecurity": "restricted"} and ([.parameters[] | {(.name): .value}] | add | .oidcIssuer == "https://keycloak.acme.example/realms/yon" and .clusterIssuer == "letsencrypt")' "$SETS_JSON"

SVC=$T/platforms/acme/projects/shop/services/web
OUT=$(helm template shop-web charts/yon-service -f $SVC/service.yaml -f $SVC/local/values.yaml --set namespace=shop --set podSecurity=restricted)
check "example service renders a Deployment in the shop namespace" \
  'any(.[]; .kind == "Deployment" and .metadata.namespace == "shop")' "$OUT"

exit $FAILED
