// The shared addons that name *.yon.localhost hosts, on the cloud's domain
// and Let's Encrypt: Grafana and its Keycloak URLs. Keycloak's Ingresses are
// keycloak.jsonnet, the YON UI yon-ui.jsonnet.
local cloud = import 'cloud.libsonnet';
local platforms = 'yon|sandbox';
// Grafana reads every platform's tenant from Loki and Tempo: here YON's and this business's.
local grafana = cloud.docs(std.strReplace(importstr '../../../addons/kube-prometheus-stack.yaml', platforms, 'yon|' + cloud.platform));
// Keycloak's cert is Let's Encrypt's: the system roots, not the local CA, verify it
[std.mergePatch(grafana[0], { spec: { source: { helm: { valuesObject: { grafana: {
  'grafana.ini': { 'auth.generic_oauth': { tls_client_ca: null } },
} } } } } })]
