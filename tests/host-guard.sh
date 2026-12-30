#!/usr/bin/env bash
set -euo pipefail
# addons/host-guard.yaml: which hostnames a namespace may serve. Static checks,
# plus every sandbox service's rendered Ingress against its project's grants (the CEL
# mirrored by hand). Needs helm and yq (the jq wrapper); never talks to a cluster.
# --live runs the real CEL instead: server dry runs on the current context, which
# must be a cluster with the sandbox's team-alpha and team-beta. Creates nothing.
cd "$(dirname "$0")/.."

FAILED=0

if [ "${1:-}" = --live ]; then
  probe() { # allowed|denied namespace description < manifest
    local out got=allowed
    out=$(kubectl -n "$2" create --dry-run=server -f - 2>&1) || true
    # A warning (validationActions Warn) names the policy as a denial does
    if grep -q yon-host-guard <<<"$out"; then got=denied; elif ! grep -q 'server dry run' <<<"$out"; then got=error; fi
    if [ "$got" = "$1" ]; then echo "ok   $1: $3"; else echo "FAIL $3: want $1, got $got: $out"; FAILED=1; fi
  }
  ingress() { # host [annotation-key]
    cat <<YAML
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: { name: host-probe, annotations: { ${2:-example.com/x}: "x" } }
spec:
  ingressClassName: none
  rules:
    - host: "$1"
      http: { paths: [{ path: /, pathType: Prefix, backend: { service: { name: x, port: { number: 80 } } } }] }
YAML
  }
  certificate() { # dnsName isCA
    cat <<YAML
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: { name: host-probe }
spec: { secretName: host-probe, dnsNames: ["$1"], isCA: $2, issuerRef: { name: yon-ca, kind: ClusterIssuer } }
YAML
  }
  ingress team-alpha.yon.localhost | probe allowed team-alpha "own name"
  ingress team-alpha-api.yon.localhost | probe allowed team-alpha "own name plus a service"
  ingress web.team-alpha.yon.localhost | probe allowed team-alpha "granted host"
  ingress team-alpha.yon.localhost nginx.ingress.kubernetes.io/whitelist-source-range |
    probe allowed team-alpha "the HTTP-01 solver's annotation"
  ingress grafana.yon.localhost | probe denied team-alpha "an add-on's host"
  ingress team-beta.yon.localhost | probe denied team-alpha "another project's host"
  ingress team-alphabet.yon.localhost | probe denied team-alpha "a lookalike prefix"
  ingress team-alpha-beta.yon.localhost | probe denied team-alpha "own prefix, but granted to team-beta (needs params)"
  ingress '*.yon.localhost' | probe denied team-alpha "wildcard"
  ingress '' | probe denied team-alpha "no host"
  for a in server-alias auth-url canary; do
    ingress team-alpha.yon.localhost "nginx.ingress.kubernetes.io/$a" | probe denied team-alpha "$a annotation"
  done
  certificate team-alpha.yon.localhost false | probe allowed team-alpha "certificate for its own name"
  certificate grafana.yon.localhost false | probe denied team-alpha "certificate for an add-on's host"
  certificate team-alpha.yon.localhost true | probe denied team-alpha "CA certificate from the shared CA"
  probe denied team-alpha "Service externalIPs" <<<'{"apiVersion":"v1","kind":"Service","metadata":{"name":"host-probe"},"spec":{"externalIPs":["203.0.113.1"],"ports":[{"port":443}]}}'
  exit $FAILED
fi

OUT=$(yq -s . addons/host-guard.yaml 2>/dev/null || echo '[]')
check() { # jq-expr description
  if echo "$OUT" | yq -e "$1" >/dev/null 2>&1; then echo "ok   $2"; else echo "FAIL $2"; FAILED=1; fi
}
VAP='.[] | select(.kind == "ValidatingAdmissionPolicy")'
BIND='.[] | select(.kind == "ValidatingAdmissionPolicyBinding")'
var() { # variable substring description
  check "$VAP | .spec.variables[] | select(.name == \"$1\") | .expression | contains($(jq -Rn --arg s "$2" '$s'))" "$3"
}
rule() { # substring description
  check "$VAP | [.spec.validations[].expression] | any(contains($(jq -Rn --arg s "$1" '$s')))" "$2"
}
check "($VAP | .metadata.name) as \$n | [$BIND | .spec.policyName == \$n] | length == 2 and all" "one policy, two bindings"
check "$VAP | .spec.failurePolicy == \"Fail\"" "failurePolicy Fail (a broken policy blocks, not waves through)"
check "[.[] | .metadata.annotations[\"argocd.argoproj.io/sync-wave\"] | tonumber < 7] | all" "syncs before projects (wave 7)"
check "[$BIND | .spec.matchResources.namespaceSelector.matchExpressions] | sort == [[{\"key\":\"yon.dev/guarded\",\"operator\":\"Exists\"}], [{\"key\":\"yon.dev/project\",\"operator\":\"Exists\"}]]" \
  "bound to project and platform-service namespaces, addons untouched"
check "[$BIND | .spec.validationActions] == [[\"Deny\"],[\"Deny\"]]" "both bindings deny (not just warn or audit)"
check "($VAP | .spec.paramKind == {\"apiVersion\":\"v1\",\"kind\":\"Namespace\"}) and ([$BIND | .spec.paramRef == {\"selector\":{\"matchLabels\":{\"app.kubernetes.io/managed-by\":\"yon\"}},\"parameterNotFoundAction\":\"Deny\"}] | all)" \
  "checked against every YON namespace"
check "$VAP | [.spec.matchConstraints.resourceRules[] | [.resources[0], (.operations | sort)]] | sort == [[\"certificaterequests\",[\"CREATE\"]],[\"certificates\",[\"CREATE\",\"UPDATE\"]],[\"ingresses\",[\"CREATE\",\"UPDATE\"]],[\"services\",[\"CREATE\",\"UPDATE\"]]]" \
  "matches Ingresses, Certificates, CertificateRequests and Services"
check "$VAP | .spec.matchConditions[] | select(.name == \"changed\") | .expression | contains(\"object.spec != oldObject.spec\") and contains(\"oldObject.metadata.annotations\")" \
  "an update skips the rules only when spec and annotations are unchanged"
var granted "yon.dev/hosts" "reads the namespace's hosts annotation"
var hosts "r.host != '' ? r.host : '*'" "a rule without a host counts as the catch-all"
var hosts "has(object.spec.defaultBackend) ? ['*']" "so does a default backend"
var foreign "startsWith(variables.ns + '-')" "own names end at a dash (shop isn't shopping)"
var taken "h in variables.grantedToOther" "a host granted to another namespace is refused"
var taken "params.metadata.name.startsWith(variables.ns + '-')" "a longer project name wins its own hosts"
rule "size(variables.foreign) == 0" "refuses other hosts"
rule "size(variables.taken) == 0" "refuses other namespaces' hosts"
rule "t.hosts.all(h, h in variables.hosts)" "TLS only for hosts it serves"
rule "k in variables.ingressAnnotations" "controller annotations: an allowlist"
rule "object.spec.isCA" "no CA certificates from a shared issuer"
rule "system:serviceaccount:cert-manager:cert-manager" "CertificateRequests from cert-manager only"
rule "externalIPs" "no Service externalIPs"

# Every host an add-on serves is reserved, so a project of that name can't take it
RESERVED=$(echo "$OUT" | jq -c "$VAP | .spec.variables[] | select(.name == \"reserved\") | .expression | gsub(\"'\"; \"\\\"\") | fromjson")
for h in $(grep -rhoE '\b[a-z0-9-]+\.yon\.localhost' addons clusters/argocd-values.yaml | cut -d. -f1 | sort -u); do
  if jq -e --arg h "$h" 'index($h) != null' <<<"$RESERVED" >/dev/null; then echo "ok   $h is reserved"; else echo "FAIL $h is an add-on's host but not reserved"; FAILED=1; fi
done

# The annotations charts/yon-service can render are all allowed
ALLOWED=$(echo "$OUT" | jq -c "$VAP | .spec.variables[] | select(.name == \"ingressAnnotations\") | .expression | gsub(\"'\"; \"\\\"\") | fromjson")
for a in $(grep -oE '[a-z.-]*(ingress\.kubernetes|cert-manager)\.io/[a-z-]+' charts/yon-service/templates/ingress.yaml | sort -u); do
  if jq -e --arg a "$a" 'index($a) != null' <<<"$ALLOWED" >/dev/null; then echo "ok   $a is allowed"; else echo "FAIL charts/yon-service sets $a, which the guard refuses"; FAILED=1; fi
done

# service.hosts reaches the annotation
if helm template x charts/yon-service -f tests/fixtures/hostports/service.yaml -f tests/fixtures/hostports/local/values.yaml --set 'service.hosts={a.example.com,b.example.com}' |
  yq -s -e '.[] | select(.kind == "Namespace") | .metadata.annotations["yon.dev/hosts"] == "a.example.com,b.example.com"' >/dev/null 2>&1; then
  echo "ok   service.hosts granted on a platform service's namespace"; else echo "FAIL service.hosts granted on a platform service's namespace"; FAILED=1; fi

# Sandbox services' Ingress hosts fit their project
fits() { # project hosts-json grants-json
  jq -n -e --arg ns "$1" --argjson hosts "$2" --argjson granted "$3" --argjson reserved "$RESERVED" '$hosts | length > 0 and all(. as $h
    | ($h | split(".")[0]) as $l | ($granted | index($h) != null)
      or (($reserved | index($l)) == null and ($l == $ns or ($l | startswith($ns + "-")))))' >/dev/null
}
for f in platforms/*/projects/*/services/*/service.yaml; do
  ns=$(cut -d/ -f4 <<<"$f")
  hosts=$(helm template x charts/yon-service --set "namespace=$ns" -f "$f" -f "$(dirname "$f")/local/values.yaml" |
    yq -s -c '[.[] | select(.kind == "Ingress") | .spec.rules[].host]')
  if fits "$ns" "$hosts" "$(yq -c '.project.hosts // []' "$(cut -d/ -f1-4 <<<"$f")/project.yaml")"; then
    echo "ok   $f: $hosts"; else echo "FAIL $f: $hosts needs a grant in project.yaml"; FAILED=1; fi
done
# So do the YON UI's: refused, it never gets a certificate, and never starts
UI=(-f addons/yon-system/yon-ui/service.yaml -f addons/yon-system/yon-ui/local/values.yaml)
UI=$(helm template yon-ui charts/yon-service "${UI[@]}" | yq -s -c '[([.[] | select(.kind == "Ingress") | .spec.rules[].host]),
  ([.[] | select(.kind == "Namespace") | .metadata.annotations["yon.dev/hosts"] // "" | split(",")[]])]')
if fits yon-ui "$(jq -c '.[0]' <<<"$UI")" "$(jq -c '.[1]' <<<"$UI")"; then
  echo "ok   the YON UI's hosts are granted"; else echo "FAIL the YON UI's hosts need service.hosts: $UI"; FAILED=1; fi
# The checker itself: an ungranted host must fail
if fits shop '["shop.example.com","grafana.example.com"]' '[]'; then echo "FAIL checker passes an ungranted host (it checks nothing)"; FAILED=1; else echo "ok   checker rejects an ungranted host"; fi

exit $FAILED
