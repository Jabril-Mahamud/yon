// Kind's projects, services and project-services ApplicationSets, reading one
// business's platform (YON_PLATFORM) instead of sandbox. No homelab platform
// ever syncs here: the paths name this one platform only.
// Charts come from this repo's release tag, the platform's files from the business's
// own repo at main. A service
// runs here only if it has this site's folder (services/<svc>/<site>/).
// Hardened as ADR 0003 asks, and enforced: valuesObject outranks the
// project.yaml/service.yaml value files, so git can't opt a project out.
local server = import 'server.libsonnet';
local dir = 'platforms/' + server.platform;
// Where <svc> sits in the generator's path. The site's folder is the last
// segment, so .path.basename no longer names the service.
local svc = { services: '{{index .path.segments 3}}', 'project-services': '{{index .path.segments 5}}' };
local project = '{{index .path.segments 3}}';
// Files per set, under $values/: the shared settings, then the site's
local files = {
  projects: [dir + '/projects/{{.path.basename}}/project.yaml'],
  services: [dir + '/services/' + svc.services + f for f in ['/service.yaml', '/' + server.site + '/values.yaml']],
  'project-services': [dir + '/projects/' + project + '/services/' + svc['project-services'] + f for f in ['/service.yaml', '/' + server.site + '/values.yaml']],
};
local paths = {
  projects: dir + '/projects/*',
  services: dir + '/services/*/' + server.site,
  'project-services': dir + '/projects/*/services/*/' + server.site,
};
local names = {
  projects: 'project-{{.path.basename}}',
  services: svc.services,
  'project-services': project + '-' + svc['project-services'],
};
local hardening = {
  // Pod Security restricted, default-deny egress (public addresses, YON's own
  // services and this server's ingress only), and no host access for
  // project-guard to grant
  // One AppProject per project: its service apps read these two repos and deploy
  // into its own namespace, nothing else.
  projects: { argoProject: true, sourceRepos: [server.repo, server.platformRepo], podSecurity: 'restricted', frontDoor: [server.nodeIP + '/32'], project: {
    restrictEgress: true, privileged: false, hostPaths: [], hostPorts: [],
  } },
  // A platform service's own namespace, the same way. project-services run in
  // a project's namespace, labelled and guarded above. hosts: a service.yaml
  // can't grant itself names beyond its own (addons/host-guard.yaml).
  // On both, restricted also gives every container a compliant securityContext
  // (charts/yon-service), so a plain yon add app passes admission.
  services: { podSecurity: 'restricted', service: { privileged: false, hostPaths: [], hostPorts: [], hosts: [] } },
  'project-services': { podSecurity: 'restricted' },
};
// project.volumes are hostPath PVs, which neither Pod Security nor the guard
// sees. A parameter, not valuesObject: --set null deletes the key, and a null
// in the Application spec might not survive the API server.
local noVolumes = [{ name: 'project.volumes', value: 'null' }];
// Services trust this Keycloak and get their certs from this server's issuer
local params = [
  { name: 'oidcIssuer', value: server.oidcIssuer },
  { name: 'clusterIssuer', value: server.clusterIssuer },
];
local appset(text) =
  // 'sandbox' is only in their paths and the platform parameter (comments drop on parse)
  local s = server.docs(std.strReplace(text, 'sandbox', server.platform))[0];
  local n = s.metadata.name;
  local spec = s.spec.template.spec;
  s { spec+: {
    generators: [g { git+: { repoURL: server.platformRepo, directories: [{ path: paths[n] }] } } for g in s.spec.generators],
    template+: {
      metadata+: { name: names[n] },
      spec: {
        [k]: spec[k]
        for k in std.objectFields(spec)
        if k != 'source'
      } + {
        [if n == 'project-services' then 'project']: project,
        [if n == 'services' then 'destination']: spec.destination { namespace: svc.services },
        sources: [
          server.params(spec.source { targetRevision: server.release }, if n == 'projects' then noVolumes else params)
          + { helm+: { valueFiles: ['$values/' + f for f in files[n]], valuesObject: hardening[n] } },
          { repoURL: server.platformRepo, targetRevision: 'main', ref: 'values' },
        ],
      },
    },
  } };
[appset(t) for t in [
  importstr '../../../addons/projects.yaml',
  importstr '../../../addons/services.yaml',
  importstr '../../../addons/project-services.yaml',
]]
