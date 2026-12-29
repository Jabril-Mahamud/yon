import { expect, test } from "vitest";
import { logsURL, metricsURL, tracesURL } from "./links";
import type { Status } from "./api";

test("logs link opens Loki on the service's pods", () => {
  const status: Status = { services: [], platform: [], otherUrls: { "monitoring/kube-prometheus-stack-grafana": "https://grafana.home" } };
  const url = new URL(logsURL(status, "media", "jobs")!);
  expect(url.origin + url.pathname).toBe("https://grafana.home/explore");
  const pane = JSON.parse(url.searchParams.get("panes")!).a;
  expect(pane.datasource).toBe("loki");
  expect(pane.queries[0].expr).toBe('{namespace="media", pod=~"jobs-.*"}');
});

test("no Grafana, no logs link", () => {
  expect(logsURL({ services: [], platform: [] }, "media", "jobs")).toBeUndefined();
});

const withGrafana: Status = { services: [], platform: [], otherUrls: { "monitoring/kube-prometheus-stack-grafana": "https://grafana.home" } };

test("metrics link opens the workload dashboard on the service", () => {
  const url = new URL(metricsURL(withGrafana, "media", "jellyfin")!);
  expect(url.pathname).toBe("/d/a164a7f0339f99e89cea5cb47e9be617");
  expect(url.searchParams.get("var-namespace")).toBe("media");
  expect(url.searchParams.get("var-workload")).toBe("jellyfin");
});

test("traces link searches Tempo by OTEL service name", () => {
  const pane = JSON.parse(new URL(tracesURL(withGrafana, "jellyfin")!).searchParams.get("panes")!).a;
  expect(pane.datasource).toBe("tempo");
  expect(pane.queries[0].query).toBe('{resource.service.name="jellyfin"}');
});
