// Let's Encrypt for a server's public hosts, HTTP-01 through ingress-nginx (its
// port 80 must be open to the internet). Ingresses use server.clusterIssuer:
// letsencrypt-staging for a first bring-up (untrusted certs, no rate limits),
// then letsencrypt. None with yon-ca: addons/cert-manager-issuer.yaml has it.
local server = import 'server.libsonnet';
local issuer(name, url) = {
  apiVersion: 'cert-manager.io/v1',
  kind: 'ClusterIssuer',
  // Wave 3, as yon-ca: after cert-manager's CRDs (addons/cert-manager.yaml)
  metadata: { name: name, annotations: { 'argocd.argoproj.io/sync-wave': '3' } },
  spec: { acme: {
    server: url,
    email: server.acmeEmail,
    privateKeySecretRef: { name: name + '-account' },
    // ClusterIP: cert-manager defaults to NodePort, which a project's quota refuses
    solvers: [{ http01: { ingress: { ingressClassName: 'nginx', serviceType: 'ClusterIP' } } }],
  } },
};
if server.localCA then [] else [
  issuer('letsencrypt', 'https://acme-v02.api.letsencrypt.org/directory'),
  issuer('letsencrypt-staging', 'https://acme-staging-v02.api.letsencrypt.org/directory'),
]
