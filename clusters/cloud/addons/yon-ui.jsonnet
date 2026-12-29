// The YON UI on a cloud VM: Kind's Application on the cloud's hosts, running
// the release pinned below (a git tag of this repo), built here by a Job on this
// cluster's buildkitd into its own registry. A new pin is a new Job name, so
// ArgoCD builds it once.
// Deploy Jobs get YON_TARGET=cloud and the domain and platform (Server.jobSpec).
local cloud = import 'cloud.libsonnet';
local ui = cloud.docs(importstr '../../../addons/yon-system/yon-ui.yaml')[0];
local chart = ui.spec.sources[0];
local svc = std.parseYaml(importstr '../../../addons/yon-system/yon-ui/service.yaml').service;
local tag = 'v0.2.0';
local ref = 'localhost:5001/yon-ui:' + tag;
local repo = 'https://github.com/Jabril-Mahamud/yon.git';
local kind = cloud.docs(importstr '../../../addons/yon-system/yon-ui/local/values.yaml')[0];
local values = std.mergePatch(kind, { service: { deployment: { containers: {
  api: {
    image: { ref: ref },
    env: [
      { name: 'YON_IMAGE', value: ref },
      { name: 'YON_REPO', value: repo },
      { name: 'YON_TARGET', value: 'cloud' },
      { name: 'YON_DOMAIN', value: cloud.domain },
      { name: 'YON_PLATFORM', value: cloud.platform },
    ],
  },
  // Let's Encrypt certs carry no ca.crt: the system roots verify Keycloak
  proxy: { args: std.filter(function(a) !std.startsWith(a, '--provider-ca-file='), svc.deployment.containers.proxy.args) },
} } } });
[
  ui + { spec+: { sources: [
    // service.yaml as Kind's, then these values
    cloud.params(chart + { helm: { valueFiles: [chart.helm.valueFiles[0]], valuesObject: values } },
                 [{ name: 'oidcIssuer', value: cloud.issuer }, { name: 'clusterIssuer', value: cloud.acmeIssuer }]),
  ] + ui.spec.sources[1:] } },
  {
    apiVersion: 'batch/v1',
    kind: 'Job',
    metadata: {
      name: 'yon-ui-build-' + tag,
      namespace: 'yon-system',
      annotations: {
        // After buildkitd and the registry (4)
        'argocd.argoproj.io/sync-wave': '7',
        // A Job's template is immutable: an edit here recreates it (and rebuilds)
        'argocd.argoproj.io/sync-options': 'Force=true,Replace=true',
      },
    },
    // No TTL: ArgoCD would recreate a deleted Job and build again
    spec: {
      // buildkitd may still be starting on a fresh VM
      backoffLimit: 6,
      activeDeadlineSeconds: 3600,
      template: { spec: {
        restartPolicy: 'Never',
        automountServiceAccountToken: false,
        containers: [{
          name: 'build',
          // buildkitd's own image: git and buildctl, already on the node
          image: 'moby/buildkit:v0.35.2',
          command: ['sh', '-c', |||
            set -eu
            git clone -q -b main "$YON_REPO" /tmp/yon && cd /tmp/yon && git checkout -q "$TAG"
            exec buildctl --addr tcp://buildkitd.yon-system:1234 \
              --tlscacert /etc/buildkit-tls/ca.crt --tlscert /etc/buildkit-tls/tls.crt --tlskey /etc/buildkit-tls/tls.key \
              build --frontend dockerfile.v0 \
              --local context=. --local dockerfile=. \
              --output "type=image,name=yon-registry:5001/yon-ui:$TAG,push=true"
          |||],
          env: [
            { name: 'YON_REPO', value: repo },
            { name: 'TAG', value: tag },
            // For a private YON repo: kind-up's read-only token, through a git helper.
            // Git only asks it when the host wants a login
            { name: 'GH_TOKEN', valueFrom: { secretKeyRef: { name: 'yon-git-read', key: 'token', optional: true } } },
            { name: 'GIT_CONFIG_COUNT', value: '1' },
            { name: 'GIT_CONFIG_KEY_0', value: 'credential.helper' },
            { name: 'GIT_CONFIG_VALUE_0', value: '!f() { echo username=x-access-token; echo "password=$GH_TOKEN"; }; f' },
          ],
          resources: { limits: { memory: '256Mi' } },
          volumeMounts: [{ name: 'buildkit-tls', mountPath: '/etc/buildkit-tls', readOnly: true }],
        }],
        volumes: [{ name: 'buildkit-tls', secret: { secretName: 'buildkit-client' } }],
      } },
    },
  },
]
