// Let's Encrypt for a cloud cluster's public hosts, HTTP-01 through
// ingress-nginx (the VM's 80 must be open). Ingresses use cloud.acmeIssuer:
// letsencrypt-staging for a first bring-up (untrusted certs, no rate limits),
// then letsencrypt. Kind's and k3s's local CA (yon-ca) stays, unused here.
local cloud = import 'cloud.libsonnet';
local issuer(name, server) = {
  apiVersion: 'cert-manager.io/v1',
  kind: 'ClusterIssuer',
  // Wave 3, as yon-ca: after cert-manager's CRDs (addons/cert-manager.yaml)
  metadata: { name: name, annotations: { 'argocd.argoproj.io/sync-wave': '3' } },
  spec: { acme: {
    server: server,
    email: cloud.acmeEmail,
    privateKeySecretRef: { name: name + '-account' },
    solvers: [{ http01: { ingress: { ingressClassName: 'nginx' } } }],
  } },
};
[
  issuer('letsencrypt', 'https://acme-v02.api.letsencrypt.org/directory'),
  issuer('letsencrypt-staging', 'https://acme-staging-v02.api.letsencrypt.org/directory'),
]
