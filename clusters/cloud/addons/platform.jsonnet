// Kind's projects, services and project-services ApplicationSets, reading one
// business's platform (YON_PLATFORM) instead of sandbox. No homelab platform
// ever syncs here: the paths name this one platform only.
// Hardened as ADR 0003 asks, and enforced: valuesObject outranks the
// project.yaml/service.yaml value files, so git can't opt a project out.
local cloud = import 'cloud.libsonnet';
local sets = [
  importstr '../../../addons/projects.yaml',
  importstr '../../../addons/services.yaml',
  importstr '../../../addons/project-services.yaml',
];
// 'sandbox' is only in their paths and the platform parameter (comments drop on parse)
local appset(text) = cloud.docs(std.strReplace(text, 'sandbox', cloud.platform))[0];
local hardening = {
  // Pod Security restricted, default-deny egress (public addresses and YON's own
  // services only), and no host access for project-guard to grant
  projects: { podSecurity: 'restricted', project: {
    restrictEgress: true, privileged: false, hostPaths: [], hostPorts: [],
  } },
  // A platform service's own namespace, the same way. project-services run in
  // a project's namespace, labelled and guarded above.
  // On both, restricted also gives every container a compliant securityContext
  // (charts/yon-service), so a plain yon add app passes admission.
  services: { podSecurity: 'restricted', service: { privileged: false, hostPaths: [], hostPorts: [] } },
  'project-services': { podSecurity: 'restricted' },
};
// project.volumes are hostPath PVs, which neither Pod Security nor the guard
// sees. A parameter, not valuesObject: --set null deletes the key, and a null
// in the Application spec might not survive the API server.
local noVolumes = [{ name: 'project.volumes', value: 'null' }];
// Services trust this Keycloak and get Let's Encrypt certs
local params = [
  { name: 'oidcIssuer', value: cloud.issuer },
  { name: 'clusterIssuer', value: cloud.acmeIssuer },
];
local harden(s) = s + { spec+: { template+: { spec+: {
  local source = s.spec.template.spec.source,
  local n = s.metadata.name,
  source: cloud.params(source, if n == 'projects' then noVolumes else params)
          + (if std.objectHas(hardening, n) then { helm+: { valuesObject: hardening[n] } } else {}),
} } } };
[harden(appset(t)) for t in sets]
