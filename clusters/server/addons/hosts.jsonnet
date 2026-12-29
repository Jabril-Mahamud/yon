// The shared addons that name *.yon.localhost hosts, on the server's domain
// and issuer: Grafana and its Keycloak URLs. Keycloak's Ingresses are
// keycloak.jsonnet, the YON UI yon-ui.jsonnet.
local server = import 'server.libsonnet';
local platforms = 'yon|sandbox';
// Grafana reads every platform's tenant from Loki and Tempo: here YON's and this business's.
local grafana = server.docs(std.strReplace(importstr '../../../addons/kube-prometheus-stack.yaml', platforms, 'yon|' + server.platform));
// Let's Encrypt: the system roots, not the local CA, verify Keycloak's cert
[if server.localCA then grafana[0] else std.mergePatch(grafana[0], { spec: { source: { helm: { valuesObject: { grafana: {
  'grafana.ini': { 'auth.generic_oauth': { tls_client_ca: null } },
} } } } } })]
