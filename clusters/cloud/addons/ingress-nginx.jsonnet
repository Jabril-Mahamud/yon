// Kind's ingress-nginx (same chart and version) on the VM's host network, 80
// and 443 (k3s with servicelb disabled). Not a LoadBalancer: kube-proxy would
// DNAT a pod's call to the VM's public IP onto the controller's pod IP, which
// project egress (restrictEgress: public addresses only) refuses. On the host
// network that call stays on a public address, so pods reach *.<domain> as
// browsers do.
local cloud = import 'cloud.libsonnet';
local app = cloud.docs(importstr '../../../addons/ingress-nginx.yaml')[0];
std.mergePatch(app, { spec: { source: { helm: { valuesObject: { controller: {
  hostNetwork: true,
  // hostNetwork pods default to the node's resolver, which can't see Services
  dnsPolicy: 'ClusterFirstWithHostNet',
  // One node: a surge pod can't bind the ports the old one holds
  updateStrategy: { type: 'Recreate' },
  // null drops Kind's host-port binding to the ingress-ready node
  hostPort: null,
  nodeSelector: null,
  tolerations: null,
  service: { type: 'ClusterIP' },
  // No LoadBalancer fills the Ingress status, so name the domain: else ArgoCD
  // keeps every Ingress Progressing
  extraArgs: { 'publish-status-address': cloud.domain },
} } } } } })
