import { useState } from "react";
import type { Schedule } from "./api";
import { logsURL } from "./links";
import { useSchedules, useStatus } from "./queries";
import { inWords, scheduleVerdict } from "./schedule";
import { ago, Loadable, PageHeader, Search, StatusText } from "./ui";

// Failures first: the reason to open this page
const states = Object.keys(scheduleVerdict) as Schedule["status"][];

export const Schedules = () => {
  const schedules = useSchedules();
  const status = useStatus();
  const [q, setQ] = useState("");
  const [only, setOnly] = useState<Set<Schedule["status"]>>(new Set());
  const all = schedules.data ?? [];
  const rows = all
    .filter((s) => `${s.project}/${s.name}`.includes(q.toLowerCase()) && (only.size === 0 || only.has(s.status)))
    .sort((a, b) => states.indexOf(a.status) - states.indexOf(b.status));

  const toggle = (s: Schedule["status"]) => {
    const next = new Set(only);
    if (next.has(s)) next.delete(s);
    else next.add(s);
    setOnly(next);
  };

  return (
    <div className="page page-split">
      <div>
        <PageHeader title="Schedules" />
        <div className="toolbar">
          <Search value={q} onChange={setQ} placeholder="Search by project or job…" />
        </div>
        <Loadable query={schedules} empty={all.length === 0}>
          <ul className="list">
            {rows.map((s) => {
              const logs = status.data && logsURL(status.data, s.namespace, s.name);
              return (
                <li key={`${s.namespace}/${s.name}`}>
                  <div>
                    <div className="card-title">
                      {s.project}/{s.name}
                    </div>
                    <div className="card-meta muted">
                      <span title={s.cron}>{inWords(s.cron)}</span>
                      {s.timeZone && ` (${s.timeZone})`} · {s.lastRun ? `last run ${ago(s.lastRun)}` : "no scheduled run yet"}
                      {s.status === "Failed" && ` · last success ${s.lastSuccess ? ago(s.lastSuccess) : "never"}`}
                      {logs && (
                        <>
                          {" · "}
                          <a href={logs} target="_blank" rel="noreferrer">
                            Logs
                          </a>
                        </>
                      )}
                    </div>
                  </div>
                  <StatusText v={scheduleVerdict[s.status]}>{s.status}</StatusText>
                </li>
              );
            })}
            {rows.length === 0 && <li className="state">No schedules match.</li>}
          </ul>
        </Loadable>
      </div>
      <aside className="side">
        <section className="box">
          <h3>Last run</h3>
          {states.map((s) => (
            <label key={s} className="check">
              <input type="checkbox" checked={only.has(s)} onChange={() => toggle(s)} />
              <StatusText v={scheduleVerdict[s]}>{s}</StatusText>
              <span className="muted right">{all.filter((x) => x.status === s).length}</span>
            </label>
          ))}
        </section>
        <section className="box">
          <h3>What's listed</h3>
          <p className="muted">
            Every Kubernetes CronJob on your platforms. A service adds one under <code>jobs</code> in its <code>service.yaml</code>. Timers outside the cluster aren't here.
          </p>
        </section>
      </aside>
    </div>
  );
};
