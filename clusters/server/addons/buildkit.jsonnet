// Kind's buildkitd (addons/yon-system/buildkit.yaml), pushing to the server
// registry's certificate-only port and with a build network that reaches the
// internet and nothing private. Dockerfile RUN steps run other people's code in
// buildkitd's own network, so the policy below is what stands between them and
// the API server, other apps, the LAN, the tailnet and the provider's metadata address.
local docs = std.parseYaml(importstr '../../../addons/yon-system/buildkit.yaml');
local toml = |||
  # Reads: plain http, like the node's own pulls
  [registry."yon-registry:5000"]
    http = true
  # Pushes: buildkitd's certificate, which a RUN step can't read
  [registry."yon-registry:5001"]
    ca = ["/etc/registry-tls/ca.crt"]
    [[registry."yon-registry:5001".keypair]]
      key = "/etc/registry-tls/tls.key"
      cert = "/etc/registry-tls/tls.crt"
|||;
local patch(d) =
  if d.kind == 'ConfigMap' then d { data: { 'buildkitd.toml': toml } }
  else if d.kind == 'Deployment' then d {
    spec+: { template+: { spec+: {
      containers: [d.spec.template.spec.containers[0] {
        volumeMounts+: [{ name: 'registry-tls', mountPath: '/etc/registry-tls', readOnly: true }],
      }],
      volumes+: [{ name: 'registry-tls', secret: { secretName: 'buildkit-client' } }],
    } } },
  }
  else d;
[patch(d) for d in docs] + [{
  apiVersion: 'networking.k8s.io/v1',
  kind: 'NetworkPolicy',
  metadata: {
    name: 'buildkitd-egress',
    namespace: 'yon-system',
    annotations: { 'argocd.argoproj.io/sync-wave': '4' },
  },
  spec: {
    podSelector: { matchLabels: { app: 'buildkitd' } },
    policyTypes: ['Egress'],
    egress: [
      {
        to: [{
          namespaceSelector: { matchLabels: { 'kubernetes.io/metadata.name': 'kube-system' } },
          podSelector: { matchLabels: { 'k8s-app': 'kube-dns' } },
        }],
        ports: [{ port: 53, protocol: 'UDP' }, { port: 53, protocol: 'TCP' }],
      },
      { to: [{ podSelector: { matchLabels: { app: 'registry' } } }], ports: [{ port: 5000, protocol: 'TCP' }, { port: 5001, protocol: 'TCP' }] },
      {
        // Web ports only: the server's own public address also answers on the API server's
        to: [{ ipBlock: { cidr: '0.0.0.0/0', except: ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '100.64.0.0/10', '169.254.0.0/16'] } }],
        ports: [{ port: 80, protocol: 'TCP' }, { port: 443, protocol: 'TCP' }],
      },
    ],
  },
}]
