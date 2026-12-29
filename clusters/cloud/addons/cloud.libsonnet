// The cloud root's extVars (clusters/cloud.yaml), and the helper that reads a
// shared addon with Kind's hosts (<name>.yon.localhost) made <name>.<domain>
// and the local CA swapped for Let's Encrypt (issuers.jsonnet).
// Not a manifest: ArgoCD renders only .jsonnet/.yaml files.
local domain = std.extVar('domain');
local acmeIssuer = std.extVar('acmeIssuer');
local replace(text, pairs) = std.foldl(function(t, p) std.strReplace(t, p[0], p[1]), pairs, text);
{
  domain: domain,
  platform: std.extVar('platform'),
  acmeEmail: std.extVar('acmeEmail'),
  // letsencrypt, or letsencrypt-staging for a first bring-up
  acmeIssuer: acmeIssuer,
  issuer: 'https://keycloak.' + domain + '/realms/yon',
  // importstr text -> a list of objects. Kind's :8080 port mapping goes too.
  docs(text)::
    local d = std.parseYaml(replace(text, [
      ['yon.localhost:8080', domain],
      ['yon.localhost', domain],
      ['cert-manager.io/cluster-issuer: yon-ca', 'cert-manager.io/cluster-issuer: ' + acmeIssuer],
    ]));
    if std.isArray(d) then d else [d],
  // Appends Helm parameters to an Application source.
  params(source, ps):: source + { helm+: { parameters: std.get(source.helm, 'parameters', []) + ps } },
}
