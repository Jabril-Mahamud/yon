import { useMemo, useState } from "react";
import { Link, useNavigate, useSearch } from "@tanstack/react-router";
import { isDeployOf, type Service, type Status } from "./api";
import { deployVerdict, serviceVerdict, verdict, type Verdict } from "./health";
import { argoURL, logsURL, metricsURL, tracesURL } from "./links";
import { useDeploys, useStatus } from "./queries";
import { ago, Dot, Loadable, PageHeader, Search, StatusText } from "./ui";

const filters = [
  { id: "all", label: "All" },
  { id: "attention", label: "Needs attention" },
  { id: "ok", label: "Healthy" },
] as const;

/** Why a card isn't green: the flags, then any pod stuck waiting. */
const reasons = (s: Service) =>
  [...new Set([...s.instances.flatMap((i) => (i.flags ?? []).map((f) => f.reason)), ...(s.pods ?? []).flatMap((p) => p.reason ?? [])])].join(" · ");

const key = (s: Service) => `${s.project}/${s.name}`;
const order: Verdict[] = ["crit", "warn", "progressing", "unknown", "ok"];

/** Worst first, then by name. */
export const ranked = (services: Service[]) =>
  services.map((s) => ({ s, v: serviceVerdict(s) })).sort((a, b) => order.indexOf(a.v) - order.indexOf(b.v) || a.s.name.localeCompare(b.s.name));

/** The card grid, shared by the Services and Project pages. `scoped`: every card is in one project, so no project tag. */
export const ServiceCards = ({
  rows,
  selected,
  onSelect,
  scoped,
}: {
  rows: { s: Service; v: Verdict }[];
  selected?: Service;
  onSelect: (s: Service) => void;
  scoped?: boolean;
}) => (
  <ul className="cards">
    {rows.map(({ s, v }) => (
      <li key={key(s)}>
        <button className={`card card-${v} ${selected && key(selected) === key(s) ? "card-on" : ""}`} onClick={() => onSelect(s)}>
          <div className="card-main">
            <div className="card-title">{s.name}</div>
            <div className="card-meta">
              <StatusText v={v} />
              {!scoped && (
                <span className="tag">
                  {s.platform}/{s.project}
                </span>
              )}
              {s.instances.length === 1 && <span className="tag">{s.instances[0].env}</span>}
              {reasons(s) && <span className="muted reason">{reasons(s)}</span>}
            </div>
          </div>
          {s.instances.length > 1 && (
            <div className="envs">
              {s.instances.map((i) => (
                <div key={i.app} className="env">
                  <div className="env-name">{i.env}</div>
                  <StatusText v={verdict(i)}>{i.health}</StatusText>
                </div>
              ))}
            </div>
          )}
        </button>
        {s.instances.find((i) => i.url) && (
          <a className="card-link" href={s.instances.find((i) => i.url)!.url} target="_blank" rel="noreferrer" title="Open app">
            ↗
          </a>
        )}
      </li>
    ))}
    {rows.length === 0 && <li className="state">No services match.</li>}
  </ul>
);

export const Services = () => {
  const search = useSearch({ from: "/services" });
  const navigate = useNavigate({ from: "/services" });
  const status = useStatus();
  const q = search.q ?? "";
  const filter = search.filter ?? "all";

  const set = (patch: Partial<typeof search>) => navigate({ search: (s) => ({ ...s, ...patch }), replace: true });

  const rows = useMemo(
    () =>
      ranked(status.data?.services ?? [])
        .filter(({ s }) => `${s.name} ${s.platform} ${s.project} ${s.instances.map((i) => i.env).join(" ")}`.includes(q.toLowerCase()))
        .filter(({ v }) => filter === "all" || (filter === "ok" ? v === "ok" : v === "crit" || v === "warn")),
    [status.data, q, filter],
  );

  const attention = (status.data?.services ?? []).filter((s) => ["crit", "warn"].includes(serviceVerdict(s))).length;
  const selected = status.data?.services.find((s) => s.name === search.svc && s.project === search.project);

  return (
    <div className="page">
      <PageHeader title="Services">
        {status.data && <span className="count">{status.data.services.length}</span>}
      </PageHeader>
      <p className="muted">A service is one deployable thing in a project: containers, a URL, environment variables, maybe a database.</p>
      <div className="toolbar">
        <Search value={q} onChange={(v) => set({ q: v || undefined })} placeholder="Search services, platforms, projects, environments…" />
        <div className="chips">
          {filters.map((f) => (
            <button key={f.id} className={`chip ${filter === f.id ? "chip-on" : ""}`} onClick={() => set({ filter: f.id === "all" ? undefined : f.id })}>
              {f.label}
              {f.id === "attention" && attention > 0 && <span className="chip-count">{attention}</span>}
            </button>
          ))}
        </div>
      </div>
      <Loadable query={status} empty={status.data?.services.length === 0}>
        <ServiceCards rows={rows} selected={selected} onSelect={(s) => set({ svc: s.name, project: s.project })} />
      </Loadable>
      {selected && status.data && <Panel s={selected} status={status.data} onClose={() => set({ svc: undefined, project: undefined })} />}
    </div>
  );
};

export const Panel = ({ s, status, onClose }: { s: Service; status: Status; onClose: () => void }) => {
  const [tab, setTab] = useState<"overview" | "deploys">("overview");
  const v = serviceVerdict(s);
  const tags = [...new Set(s.instances.flatMap((i) => i.tags ?? []))];
  const url = s.instances.find((i) => i.url)?.url;

  return (
    <>
      <div className="scrim" onClick={onClose} />
      <aside className="panel" aria-label={s.name}>
        <div className="panel-head">
          <h2>{s.name}</h2>
          <button className="icon-btn" onClick={onClose} aria-label="Close">
            ✕
          </button>
        </div>
        <dl className="info">
          <dt>State</dt>
          <dd>
            <StatusText v={v} />
          </dd>
          <dt>Endpoint</dt>
          <dd>{url ? <a href={url} target="_blank" rel="noreferrer">{url} ↗</a> : <span className="muted">No endpoint exposed</span>}</dd>
          <dt>Images</dt>
          <dd>{tags.length ? tags.map((t) => <code key={t}>{t}</code>) : <span className="muted">No image found</span>}</dd>
          <dt>Platform</dt>
          <dd>
            <Link to="/platforms/$platform" params={{ platform: s.platform }}>
              {s.platform}
            </Link>
          </dd>
          <dt>Project</dt>
          <dd>
            <Link to="/projects/$project" params={{ project: s.project }}>
              {s.project}
            </Link>
          </dd>
          <dt>Namespace</dt>
          <dd>
            <code>{s.namespace}</code>
          </dd>
          <dt>Source</dt>
          <dd>
            <code>{s.dir}</code>
          </dd>
        </dl>
        <Observe s={s} status={status} />
        <div className="tabs">
          <button className={tab === "overview" ? "tab-on" : ""} onClick={() => setTab("overview")}>
            Overview
          </button>
          <button className={tab === "deploys" ? "tab-on" : ""} onClick={() => setTab("deploys")}>
            Deploys
          </button>
        </div>
        <div className="panel-body">{tab === "overview" ? <Overview s={s} status={status} /> : <ServiceDeploys s={s} />}</div>
      </aside>
    </>
  );
};

/** One row of deep links into Grafana. Absent when the cluster has no Grafana. */
const Observe = ({ s, status }: { s: Service; status: Status }) => {
  const links = [
    { label: "Logs", url: logsURL(status, s.namespace, s.name) },
    { label: "Metrics", url: metricsURL(status, s.namespace, s.name) },
    { label: "Traces", url: tracesURL(status, s.name) },
  ].filter((l) => l.url);
  if (!links.length) return null;
  return (
    <div className="observe">
      {links.map((l) => (
        <a key={l.label} className="chip" href={l.url} target="_blank" rel="noreferrer">
          {l.label} ↗
        </a>
      ))}
    </div>
  );
};

const Overview = ({ s, status }: { s: Service; status: Status }) => {
  const flags = s.instances.flatMap((i) => (i.flags ?? []).map((f) => ({ ...f, env: i.env })));
  return (
    <>
      <h3>Environments</h3>
      <table className="table">
        <thead>
          <tr>
            <th>Env</th>
            <th>Health</th>
            <th>Sync</th>
            <th />
          </tr>
        </thead>
        <tbody>
          {s.instances.map((i) => {
            const argo = argoURL(status, i.app);
            return (
              <tr key={i.app}>
                <td>{i.env}</td>
                <td>
                  <StatusText v={verdict(i)}>{i.health}</StatusText>
                </td>
                <td>{i.sync}</td>
                <td className="right">
                  {argo && <a href={argo} target="_blank" rel="noreferrer">ArgoCD ↗</a>}
                </td>
              </tr>
            );
          })}
        </tbody>
      </table>

      <h3>Alerts</h3>
      {flags.length === 0 ? (
        <div className="all-good">
          <span className="all-good-mark">✓</span>No issues right now
        </div>
      ) : (
        <ul className="flags">
          {flags.map((f, n) => (
            <li key={n}>
              <Dot v={f.severity} />
              <span>{f.reason}</span>
              <span className="muted">{f.env}</span>
            </li>
          ))}
        </ul>
      )}

      <h3>Pods</h3>
      {s.pods?.length ? (
        <table className="table">
          <thead>
            <tr>
              <th>Pod</th>
              <th>Ready</th>
              <th className="right">Restarts</th>
            </tr>
          </thead>
          <tbody>
            {s.pods.map((p) => (
              <tr key={p.name}>
                <td>
                  <code>{p.name}</code>
                  {p.reason && <div className="danger">{p.reason}</div>}
                </td>
                <td>
                  <StatusText v={p.ready ? "ok" : p.reason ? "crit" : "progressing"}>{p.ready ? "Ready" : p.phase}</StatusText>
                </td>
                <td className="right">{p.restarts}</td>
              </tr>
            ))}
          </tbody>
        </table>
      ) : (
        <div className="muted">No pods (scaled to zero, or a job-only service).</div>
      )}
    </>
  );
};

const ServiceDeploys = ({ s }: { s: Service }) => {
  const deploys = useDeploys();
  const mine = (deploys.data ?? []).filter((d) => isDeployOf(d, s));
  return (
    <Loadable query={deploys} empty={mine.length === 0}>
      <ul className="rows">
        {mine.map((d) => (
          <li key={d.id}>
            <StatusText v={deployVerdict[d.status]}>{d.status}</StatusText>
            <span className="muted">{d.requestedBy}</span>
            <span className="muted right">{ago(d.started)}</span>
          </li>
        ))}
      </ul>
    </Loadable>
  );
};
