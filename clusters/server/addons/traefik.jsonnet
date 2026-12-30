// The server's ingress. Kind and home still run ingress-nginx, which gets no more
// fixes; Traefik reads the same Ingresses, class and annotations, so charts don't
// change. Its other providers stay off: an IngressRoute or a Gateway would bypass
// host-guard, which only reads Ingresses.
//
// On the server's host network, 80 and 443 (k3s with servicelb disabled). Not a
// LoadBalancer: kube-proxy would DNAT a pod's call to the server's own IP onto the
// controller's pod IP, which project egress (restrictEgress: public addresses
// only) refuses. On the host network the address stays the server's (public, or
// platform.jsonnet's frontDoor), so pods reach *.<domain> as browsers do, and the
// Keycloak admin allowlist sees real client addresses.
local server = import 'server.libsonnet';
[
  {
    apiVersion: 'argoproj.io/v1alpha1',
    kind: 'Application',
    metadata: { name: 'traefik', namespace: 'argocd', annotations: { 'argocd.argoproj.io/sync-wave': '0' } },
    spec: {
      project: 'default',
      source: {
        repoURL: 'https://traefik.github.io/charts',
        chart: 'traefik',
        targetRevision: '43.4.0',
        helm: { valuesObject: {
          global: {
            checkNewVersion: false,
            sendAnonymousUsage: false,
            // X_Forwarded_User reads as X-Forwarded-User to many backends: drop it, as nginx does
            aliasHeadersStrategy: 'delete',
          },
          providers: {
            kubernetesCRD: { enabled: false },
            kubernetesIngress: { enabled: false },
            kubernetesIngressNGINX: {
              enabled: true,
              // The chart's class names Traefik as its controller, so match by name
              ingressClassByName: true,
              // No LoadBalancer fills the Ingress status, so name the domain: else
              // ArgoCD keeps every Ingress Progressing
              publishStatusAddress: server.domain,
              // Such a Service can name any host, 127.0.0.1 included
              disableSvcExternalName: true,
              // A stopped pod's address answers nothing: at the default 60s, requests
              // hung for a minute at every restart. Seconds, then the next try.
              proxyConnectTimeout: 1,
            },
          },
          // And notice the new pod sooner (default 2s)
          additionalArguments: ['--providers.providersThrottleDuration=200ms'],
          ingressClass: { name: 'nginx' },
          hostNetwork: true,
          deployment: { dnsPolicy: 'ClusterFirstWithHostNet' },
          // One node: a surge pod can't bind the ports the old one holds
          updateStrategy: { type: 'Recreate', rollingUpdate: null },
          service: { enabled: false },
          api: { dashboard: false },
          accessLog: { enabled: true },
          // Its port is node-exporter's; IngressDown watches the Deployment instead
          metrics: { prometheus: null },
          ports: {
            // The health check, not for the network
            traefik: { hostIP: '127.0.0.1' },
            metrics: { enabled: false },
            web: { port: 80 },
            websecure: { port: 443 },
          },
          // Root for 80 and 443 only: the binary has no file capability, so any
          // other user would lose this one
          securityContext: { capabilities: { drop: ['ALL'], add: ['NET_BIND_SERVICE'] } },
          podSecurityContext: { runAsUser: 0, runAsGroup: 0, runAsNonRoot: false },
          resources: { requests: { cpu: '50m', memory: '64Mi' }, limits: { memory: '512Mi' } },
        } },
      },
      destination: { server: 'https://kubernetes.default.svc', namespace: 'traefik' },
      syncPolicy: {
        automated: { prune: true, selfHeal: true },
        syncOptions: ['CreateNamespace=true', 'ServerSideApply=true'],
      },
    },
  },
]
