// The server root's extVars (clusters/server.yaml), and the helper that reads a
// shared addon with Kind's hosts (<name>.yon.localhost) made <name>.<domain>
// and Kind's issuer swapped for this server's.
// Not a manifest: ArgoCD renders only .jsonnet/.yaml files.
local domain = std.extVar('domain');
local clusterIssuer = std.extVar('issuer');
local replace(text, pairs) = std.foldl(function(t, p) std.strReplace(t, p[0], p[1]), pairs, text);
{
  domain: domain,
  platform: std.extVar('platform'),
  // The settings folder this place reads: <service>/<site>/values.yaml
  site: std.extVar('site'),
  // This repo's tag: charts, addons and the UI image all come from it
  release: std.extVar('release'),
  repo: 'https://github.com/Jabril-Mahamud/yon.git',
  // The business's own repo: its platforms/, read from main, and where yon-ui deploys push
  platformRepo: std.extVar('platformRepo'),
  // The owner's address, and where Let's Encrypt writes
  acmeEmail: std.extVar('acmeEmail'),
  // letsencrypt, letsencrypt-staging (a first bring-up) or yon-ca (own CA)
  clusterIssuer: clusterIssuer,
  // yon-ca: Keycloak's cert is the local CA's, so its clients keep Kind's CA
  // settings. Otherwise the system roots verify it.
  localCA: clusterIssuer == 'yon-ca',
  // Comma-separated CIDRs that may open Keycloak's admin pages
  adminCidrs: std.extVar('adminCidrs'),
  // The server's own address, where its hostNetwork ingress listens
  nodeIP: std.extVar('nodeIP'),
  oidcIssuer: 'https://keycloak.' + domain + '/realms/yon',
  replace:: replace,
  // importstr text -> a list of objects. Kind's :8080 port mapping goes too.
  docs(text)::
    local d = std.parseYaml(replace(text, [
      ['yon.localhost:8080', domain],
      ['yon.localhost', domain],
      ['cert-manager.io/cluster-issuer: yon-ca', 'cert-manager.io/cluster-issuer: ' + clusterIssuer],
    ]));
    if std.isArray(d) then d else [d],
  // Appends Helm parameters to an Application source.
  params(source, ps):: source + { helm+: { parameters: std.get(source.helm, 'parameters', []) + ps } },
}
