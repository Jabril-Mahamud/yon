import type { Status } from "./api";

const other = (status: Status | undefined, match: (k: string) => boolean) => Object.entries(status?.otherUrls ?? {}).find(([k]) => match(k))?.[1];

export const grafana = (status?: Status) => other(status, (k) => k.includes("grafana"));

export const argoURL = (status: Status, app: string) => {
  const base = other(status, (k) => k.startsWith("argocd/"));
  return base ? `${base}/applications/argocd/${app}` : undefined;
};

/** Grafana Explore with one query. Datasource uids `loki` and `tempo` are pinned in addons/kube-prometheus-stack.yaml */
const explore = (status: Status, uid: string, query: Record<string, string>) => {
  const base = grafana(status);
  if (!base) return undefined;
  const panes = { a: { datasource: uid, queries: [{ refId: "A", ...query, datasource: { type: uid, uid } }], range: { from: "now-24h", to: "now" } } };
  return `${base}/explore?schemaVersion=1&orgId=1&panes=${encodeURIComponent(JSON.stringify(panes))}`;
};

/** Loki on the service's pods. */
export const logsURL = (status: Status, namespace: string, service: string) =>
  explore(status, "loki", { expr: `{namespace="${namespace}", pod=~"${service}-.*"}` });

/** Tempo by OTEL_SERVICE_NAME, which charts/yon-service sets to the service name. */
export const tracesURL = (status: Status, service: string) =>
  explore(status, "tempo", { queryType: "traceql", query: `{resource.service.name="${service}"}` });

/** kube-prometheus-stack's "Compute Resources / Workload" dashboard; its uid ships with the chart. */
export const metricsURL = (status: Status, namespace: string, service: string) => {
  const base = grafana(status);
  return base && `${base}/d/a164a7f0339f99e89cea5cb47e9be617?var-namespace=${encodeURIComponent(namespace)}&var-workload=${encodeURIComponent(service)}`;
};
