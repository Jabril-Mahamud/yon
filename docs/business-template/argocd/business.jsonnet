// The business's whole GitOps setup: its projects and their services from this
// repo, rendered by YON's charts, in ArgoCD's multi-source form: the chart comes
// from the YON repo at the server's release, the values from this repo's main
// through the `values` ref.
// Nothing to fill in: each server's `yon up` passes its own settings, so the
// same file serves every site (docs: clusters/server/README.md, "Both").
// business-*: the server root already has ApplicationSets named projects and
// project-services (for YON's own platforms/<platform>); the same names would fight.
local repo = std.extVar('repo');  // this repo
local yon = 'https://github.com/Jabril-Mahamud/yon.git';
local site = std.extVar('site');
local appset(name, wave, path, template) = {
  apiVersion: 'argoproj.io/v1alpha1',
  kind: 'ApplicationSet',
  metadata: { name: name, namespace: 'argocd', annotations: { 'argocd.argoproj.io/sync-wave': wave } },
  spec: {
    goTemplate: true,
    goTemplateOptions: ['missingkey=error'],
    // Orphan, never cascade: a deleted app would take its YonPostgres DB with it
    syncPolicy: { preserveResourcesOnDeletion: true },
    generators: [{ git: { repoURL: repo, revision: 'main', directories: [{ path: path }] } }],
    template: template,
  },
};
local sources(chart, helm) = [
  { repoURL: yon, targetRevision: std.extVar('release'), path: 'charts/' + chart, helm: helm },
  { repoURL: repo, targetRevision: 'main', ref: 'values' },
];
local cluster = 'https://kubernetes.default.svc';
// platforms/<p>/projects/<project>/services/<svc>/<site>: 1, 3 and 5
local project = '{{index .path.segments 3}}';
local svc = '{{index .path.segments 5}}';
local svcDir = '$values/platforms/{{index .path.segments 1}}/projects/' + project + '/services/' + svc;
[
  appset('business-projects', '7', 'platforms/*/projects/*', {
    metadata: { name: 'project-{{.path.basename}}' },
    spec: {
      // The chart renders the project's AppProject; this app stays in default
      // because it creates that project.
      project: 'default',
      sources: sources('yon-project', {
        parameters: [
          { name: 'argoProject', value: 'true' },
          // platforms/<platform>/projects/<project>: the Keycloak groups' prefix
          { name: 'platform', value: '{{index .path.segments 1}}' },
          // The project's service apps read from both repos
          { name: 'sourceRepos[0]', value: yon },
          { name: 'sourceRepos[1]', value: repo },
          // project.volumes are hostPath PVs, which Pod Security doesn't see
          { name: 'project.volumes', value: 'null' },
        ],
        // The server profile's hardening (clusters/server/addons/platform.jsonnet):
        // valuesObject outranks project.yaml, so a project can't opt out.
        // shortcut: no frontDoor, so restrictEgress can't reach this cluster's
        // ingress; add the server's address here when a project restricts egress.
        valuesObject: { podSecurity: 'restricted', project: { privileged: false, hostPaths: [], hostPorts: [] } },
        valueFiles: ['$values/{{.path.path}}/project.yaml'],
      }),
      destination: { server: cluster, namespace: '{{.path.basename}}' },
      syncPolicy: { automated: { prune: true, selfHeal: true }, syncOptions: ['ServerSideApply=true'] },
    },
  }),
  // Wave 8: after projects (7) creates the namespaces and AppProjects. Only
  // services with this site's folder, which holds its hosts and image refs.
  appset('business-project-services', '8', 'platforms/*/projects/*/services/*/' + site, {
    metadata: { name: project + '-' + svc },
    spec: {
      project: project,
      sources: sources('yon-service', {
        parameters: [
          { name: 'namespace', value: project },
          // The server's own Keycloak and certificate issuer
          { name: 'oidcIssuer', value: 'https://keycloak.' + std.extVar('domain') + '/realms/yon' },
          { name: 'clusterIssuer', value: std.extVar('issuer') },
        ],
        // Every container gets a restricted securityContext (charts/yon-service)
        valuesObject: { podSecurity: 'restricted' },
        valueFiles: [svcDir + '/service.yaml', svcDir + '/' + site + '/values.yaml'],
      }),
      destination: { server: cluster, namespace: project },
      syncPolicy: {
        automated: { prune: true, selfHeal: true },
        syncOptions: ['ServerSideApply=true', 'SkipDryRunOnMissingResource=true'],
        retry: { limit: 10, backoff: { duration: '30s', factor: 2, maxDuration: '5m' } },
      },
    },
  }),
]
