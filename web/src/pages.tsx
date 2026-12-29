import { useState } from "react";
import { Link, Navigate, useNavigate, useParams, useSearch } from "@tanstack/react-router";
import type { Deploy, Project, Service } from "./api";
import { deployVerdict, serviceVerdict, verdict, worst } from "./health";
import { grafana } from "./links";
import { useDeploys, useMe, usePlatform, usePlatforms, useProject, useStatus } from "./queries";
import { NewProject, NewService } from "./deploy";
import { Panel, ranked, ServiceCards } from "./services";
import { ago, duration, Loadable, PageHeader, Search, StatusText } from "./ui";

const states: Deploy["status"][] = ["Succeeded", "Running", "Failed", "Pending"];

export const Deploys = () => {
  const deploys = useDeploys();
  const [q, setQ] = useState("");
  const [only, setOnly] = useState<Set<Deploy["status"]>>(new Set());
  const all = deploys.data ?? [];
  const rows = all.filter((d) => d.service.includes(q.toLowerCase()) && (only.size === 0 || only.has(d.status)));

  const toggle = (s: Deploy["status"]) => {
    const next = new Set(only);
    if (next.has(s)) next.delete(s);
    else next.add(s);
    setOnly(next);
  };

  return (
    <div className="page page-split">
      <div>
        <PageHeader title="Deploys" />
        <div className="toolbar">
          <Search value={q} onChange={setQ} placeholder="Search deploys by service…" />
        </div>
        <Loadable query={deploys} empty={all.length === 0}>
          <ul className="list">
            {rows.map((d) => (
              <li key={d.id}>
                <div>
                  <div className="card-title">
                    <Link to="/deploys/$id" params={{ id: d.id }}>
                      {d.service}
                    </Link>
                  </div>
                  <div className="card-meta muted">
                    <code>{d.id}</code> · {d.requestedBy} · {ago(d.started)} · {duration(d.started, d.finished)}
                  </div>
                </div>
                <StatusText v={deployVerdict[d.status]}>{d.status}</StatusText>
              </li>
            ))}
            {rows.length === 0 && <li className="state">No deploys match.</li>}
          </ul>
        </Loadable>
      </div>
      <aside className="side">
        <section className="box">
          <h3>Deploy state</h3>
          {states.map((s) => (
            <label key={s} className="check">
              <input type="checkbox" checked={only.has(s)} onChange={() => toggle(s)} />
              <StatusText v={deployVerdict[s]}>{s}</StatusText>
              <span className="muted right">{all.filter((d) => d.status === s).length}</span>
            </label>
          ))}
        </section>
        <section className="box">
          <h3>How deploys work</h3>
          <p className="muted">
            A deploy runs <code>yon add</code> in a Job: build with BuildKit, push to the registry, commit the service to <code>main</code>. ArgoCD syncs it.
            Jobs are kept for 7 days; git history is the permanent record.
          </p>
        </section>
      </aside>
    </div>
  );
};

const QuotaBar = ({ p }: { p: Project }) => {
  const pct = Math.round(p.peakUse * 100);
  return (
    <div className="quota">
      <div className="quota-label">
        <span>{p.peak ?? "quota"}</span>
        <span>{pct}%</span>
      </div>
      <div className="bar">
        <div className={`bar-fill ${pct >= 90 ? "bar-crit" : pct >= 75 ? "bar-warn" : ""}`} style={{ width: `${Math.min(pct, 100)}%` }} />
      </div>
    </div>
  );
};

const plural = (n: number, word: string) => `${n} ${word}${n === 1 ? "" : "s"}`;

export const Platforms = () => {
  const platforms = usePlatforms();
  const status = useStatus();
  // One platform: nothing to choose, go straight in.
  if (platforms.data?.length === 1) return <Navigate to="/platforms/$platform" params={{ platform: platforms.data[0].name }} replace />;
  return (
    <div className="page">
      <PageHeader title="Platforms" />
      <p className="muted">A platform is one user's or business's own space, isolated from every other platform.</p>
      <Loadable query={platforms} empty={platforms.data?.length === 0}>
        <ul className="grid">
          {platforms.data?.map((p) => (
            <li key={p.name} className="box">
              <div className="card-title">
                <Link to="/platforms/$platform" params={{ platform: p.name }}>
                  {p.name}
                </Link>
              </div>
              <div className="muted">
                {plural(p.projects.length, "project")} · {plural(p.services, "service")}
              </div>
              {status.data && <StatusText v={worst(status.data.services.filter((s) => s.platform === p.name).map(serviceVerdict))} />}
            </li>
          ))}
        </ul>
      </Loadable>
    </div>
  );
};

export const PlatformPage = () => {
  const { platform } = useParams({ from: "/platforms/$platform" });
  const p = usePlatform(platform);
  const status = useStatus();
  const obs = grafana(status.data);
  const projects = p.data?.projects.filter((pr) => !pr.platformService) ?? [];
  const own = p.data?.projects.filter((pr) => pr.platformService) ?? [];
  const me = useMe();
  const [adding, setAdding] = useState(false);
  // Same rule as POST /api/projects: yon-admins, or this platform's admins
  const canAdd = (me.data?.admin || me.data?.roles[platform] === "admin") && me.data?.deploysEnabled;
  return (
    <div className="page page-split">
      <div>
        <PageHeader title={platform}>
          {status.data && <StatusText v={worst(status.data.services.filter((s) => s.platform === platform).map(serviceVerdict))} />}
          <span className="spacer" />
          {canAdd && (
            <button className="primary" onClick={() => setAdding(true)}>
              New project
            </button>
          )}
        </PageHeader>
        <p className="muted">A platform's projects: each is one product in its own namespace, with its own quota and services.</p>
        <Loadable query={p} empty={p.data?.projects.length === 0}>
          {projects.length > 0 && <h3>Projects</h3>}
          <ul className="grid">
            {projects.map((pr) => (
              <li key={pr.name} className="box">
                <div className="card-title">
                  <Link to="/projects/$project" params={{ project: pr.name }}>
                    {pr.name}
                  </Link>
                </div>
                <div className="muted">{plural(pr.services, "service")}</div>
                <QuotaBar p={pr} />
              </li>
            ))}
          </ul>
          {own.length > 0 && (
            <>
              <h3>Platform services</h3>
              <p className="muted">Shared by every project, each in its own namespace with no quota.</p>
              <ul className="grid grid-tight">
                {own.map((pr) => (
                  <li key={pr.name}>
                    <Link className="box tool" to="/projects/$project" params={{ project: pr.name }}>
                      <span className="card-title">{pr.name}</span>
                    </Link>
                  </li>
                ))}
              </ul>
            </>
          )}
        </Loadable>
        {/* Platform yon is YON running on itself: its addons are the shared infrastructure */}
        {platform === "yon" && <YonInfra />}
      </div>
      <aside className="side">
        <section className="box">
          <h3>Observability</h3>
          {obs ? (
            <a href={obs} target="_blank" rel="noreferrer">
              Dashboards, logs, traces ↗
            </a>
          ) : (
            <span className="muted">No Grafana on this cluster.</span>
          )}
        </section>
      </aside>
      {adding && <NewProject platform={platform} onClose={() => setAdding(false)} />}
    </div>
  );
};

export const ProjectPage = () => {
  const { project } = useParams({ from: "/projects/$project" });
  const search = useSearch({ from: "/projects/$project" });
  const navigate = useNavigate({ from: "/projects/$project" });
  const p = useProject(project);
  const status = useStatus();
  const deploys = useDeploys();
  const me = useMe();
  const [adding, setAdding] = useState(false);
  // Platform YON's projects are unlabelled namespaces: `yon add --project` can't target them.
  const role = p.data && me.data?.roles[p.data.platform];
  const canAdd =
    (me.data?.admin || role === "member" || role === "admin") && me.data?.deploysEnabled && p.data && p.data.platform !== "yon";
  const mine = (status.data?.services ?? []).filter((s) => s.project === project);
  const names = new Set(mine.map((s) => s.name));
  const recent = (deploys.data ?? []).filter((d) => names.has(d.service)).slice(0, 5);
  const selected = mine.find((s) => s.name === search.svc);
  const set = (svc?: string) => navigate({ search: { svc }, replace: true });
  const cards = (rows: Service[]) => <ServiceCards rows={ranked(rows)} selected={selected} onSelect={(s) => set(s.name)} scoped />;
  // Named groups by name, ungrouped ("") last as "Other".
  const groups = [...new Set(mine.map((s) => s.group ?? ""))].sort((a, b) => (!a ? 1 : !b ? -1 : a.localeCompare(b)));

  return (
    <div className="page page-split">
      <div>
        <PageHeader title={project}>
          {p.data && (
            <Link className="tag" to="/platforms/$platform" params={{ platform: p.data.platform }}>
              {p.data.platform}
            </Link>
          )}
          {status.data && <StatusText v={worst(mine.map(serviceVerdict))} />}
          <span className="spacer" />
          {canAdd && (
            <button className="primary" onClick={() => setAdding(true)}>
              New service
            </button>
          )}
        </PageHeader>
        <p className="muted">A project is one product: one namespace with its own quota, databases and services.</p>
        <Loadable query={status} empty={mine.length === 0}>
          {groups.some(Boolean)
            ? groups.map((g) => (
                <section key={g}>
                  <h3>{g || "Other"}</h3>
                  {p.data?.groups?.[g] && <p className="muted">{p.data.groups[g]}</p>}
                  {cards(mine.filter((s) => (s.group ?? "") === g))}
                </section>
              ))
            : cards(mine)}
        </Loadable>
      </div>
      <aside className="side">
        <section className="box">
          <h3>Quota</h3>
          <Loadable query={p}>{p.data && <QuotaBar p={p.data} />}</Loadable>
        </section>
        <section className="box">
          <h3>Recent deploys</h3>
          {recent.length === 0 ? (
            <span className="muted">None in the last 7 days.</span>
          ) : (
            <ul className="rows">
              {recent.map((d) => (
                <li key={d.id}>
                  <Link to="/deploys/$id" params={{ id: d.id }}>
                    {d.service}
                  </Link>
                  <StatusText v={deployVerdict[d.status]}>{d.status}</StatusText>
                  <span className="muted right">{ago(d.started)}</span>
                </li>
              ))}
            </ul>
          )}
        </section>
      </aside>
      {selected && status.data && <Panel s={selected} status={status.data} onClose={() => set(undefined)} />}
      {adding && <NewService project={project} onClose={() => setAdding(false)} />}
    </div>
  );
};

const linkName = (key: string) => key.split("/")[0];

/** YON itself: the shared infrastructure every platform runs on. */
const YonInfra = () => {
  const status = useStatus();
  const apps = status.data?.platform ?? [];
  return (
    <Loadable query={status} empty={apps.length === 0}>
      <h3>Tools</h3>
      <ul className="grid grid-tight">
        {Object.entries(status.data?.otherUrls ?? {}).map(([k, url]) => (
          <li key={k}>
            <a className="box tool" href={url} target="_blank" rel="noreferrer">
              <span className="card-title">{linkName(k)}</span>
              <span className="muted">{url} ↗</span>
            </a>
          </li>
        ))}
      </ul>
      <h3>Addons {status.data && <StatusText v={worst(apps.map(verdict))} />}</h3>
      <table className="table">
        <thead>
          <tr>
            <th>App</th>
            <th>Health</th>
            <th>Sync</th>
            <th>Alerts</th>
          </tr>
        </thead>
        <tbody>
          {apps.map((a) => (
            <tr key={a.name}>
              <td>{a.name}</td>
              <td>
                <StatusText v={verdict(a)}>{a.health}</StatusText>
              </td>
              <td>{a.sync}</td>
              <td className="muted">{a.flags?.map((f) => f.reason).join(", ")}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </Loadable>
  );
};
