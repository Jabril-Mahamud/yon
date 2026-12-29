// keycloak.<domain> as two Ingresses on one host. The public one serves only
// the yon realm and the login theme's files. The admin console (/admin) and
// the master realm answer only the admin-cidrs setting (kind-up.sh's default:
// Tailscale's 100.64.0.0/10 and fd7a:115c:a1e0::/48, and loopback). The allowlist sees real client IPs: ingress-nginx runs on the host
// network here (ingress-nginx.jsonnet), so kube-proxy never SNATs, and it
// trusts no X-Forwarded-For (use-forwarded-headers stays off). Over
// Tailscale, admins pin the name to the server's tailnet IP (clusters/server/README.md).
local server = import 'server.libsonnet';
local kind = server.docs(importstr '../../../addons/keycloak/ingress.yaml')[0];
local rule = kind.spec.rules[0];
local ing(name, paths, annotations) = std.mergePatch(kind, {
  metadata: { name: name, annotations: annotations },
  spec: { rules: [rule { http: { paths: [
    { path: p, pathType: 'Prefix', backend: rule.http.paths[0].backend }
    for p in paths
  ] } }] },
});
[
  ing('keycloak', ['/realms/yon', '/resources'], {}),
  ing('keycloak-admin', ['/admin', '/realms/master'], {
    // Same host and keycloak-tls: cert-manager issues it for the public one only
    'cert-manager.io/cluster-issuer': null,
    'nginx.ingress.kubernetes.io/whitelist-source-range': server.adminCidrs,
  }),
]
