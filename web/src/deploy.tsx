import { useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { Link, useNavigate, useParams } from "@tanstack/react-router";
import { api, type DeployRequest, type Needs } from "./api";
import { deployVerdict } from "./health";
import { mergeNeeds, sendable, type Secret } from "./needs";
import { useDeploy, useDeployLogs } from "./queries";
import { ago, duration, Loadable, PageHeader, StatusText } from "./ui";

/** `yon add` as a form, into one project. Submit lands on the Deploy page. */
export const NewService = ({ project, onClose }: { project: string; onClose: () => void }) => {
  const navigate = useNavigate();
  const client = useQueryClient();
  const [repo, setRepo] = useState("");
  const [name, setName] = useState("");
  const [postgres, setPostgres] = useState(false);
  const [secrets, setSecrets] = useState<Secret[]>([]);
  const [buildArgs, setBuildArgs] = useState("");

  // What yon add would detect: a deploy Job can't prompt, so the form asks up front.
  const needs = useMutation({
    mutationFn: (r: string) => api<Needs>(`/api/repo-needs?repo=${encodeURIComponent(r)}`),
    onSuccess: (n) => {
      if (n.postgres) setPostgres(true);
      setSecrets((s) => mergeNeeds(s, n.secrets));
    },
  });
  const checkRepo = () => {
    const r = repo.trim();
    if (r && r !== needs.variables) needs.mutate(r);
  };

  const create = useMutation({
    mutationFn: (req: DeployRequest) => api<{ id: string }>("/api/deploys", { method: "POST", body: JSON.stringify(req) }),
    onSuccess: ({ id }) => {
      client.invalidateQueries({ queryKey: ["deploys"] });
      navigate({ to: "/deploys/$id", params: { id } });
    },
  });

  const submit = (e: FormEvent) => {
    e.preventDefault();
    create.mutate({
      repo: repo.trim(),
      name: name.trim() || undefined,
      project,
      postgres,
      secrets: sendable(secrets),
      buildArgs: buildArgs.split("\n").map((l) => l.trim()).filter(Boolean),
    });
  };

  const setSecret = (i: number, patch: Partial<Secret>) => setSecrets(secrets.map((s, n) => (n === i ? { ...s, ...patch } : s)));

  return (
    <>
      <div className="scrim" onClick={onClose} />
      <aside className="panel" aria-label="New service">
        <div className="panel-head">
          <h2>New service in {project}</h2>
          <button className="icon-btn" onClick={onClose} aria-label="Close">
            ✕
          </button>
        </div>
        <form className="form" onSubmit={submit}>
          <label>
            Repository
            <input required value={repo} onChange={(e) => setRepo(e.target.value)} onBlur={checkRepo} placeholder="https://github.com/owner/repo" />
          </label>
          {needs.isPending && <div className="muted">Reading the repo…</div>}
          {needs.error && <div className="state state-error">Couldn't read the repo: {needs.error.message}</div>}
          {needs.data && (
            <div className="muted">
              {needs.data.postgres ? `Postgres: ${needs.data.postgresFrom} runs it. ` : ""}
              {needs.data.secrets.length ? `${needs.data.secrets.length} secret(s) from .env.example; an empty one is skipped.` : "No secrets in .env.example."}
            </div>
          )}
          <label>
            Name
            <input value={name} onChange={(e) => setName(e.target.value)} placeholder="From the repo name" />
          </label>
          <label className="check">
            <input type="checkbox" checked={postgres} onChange={(e) => setPostgres(e.target.checked)} />
            Postgres database
          </label>
          <fieldset>
            <legend>Secrets</legend>
            {secrets.map((s, i) => (
              <div key={i} className="form-row">
                <input aria-label="Key" title={s.detected ? "From the repo's .env.example" : undefined} value={s.key} onChange={(e) => setSecret(i, { key: e.target.value })} placeholder="API_KEY" />
                <input aria-label="Value" type="password" autoComplete="off" value={s.value} onChange={(e) => setSecret(i, { value: e.target.value })} />
                <button type="button" className="icon-btn" onClick={() => setSecrets(secrets.filter((_, n) => n !== i))} aria-label="Remove">
                  ✕
                </button>
              </div>
            ))}
            <button type="button" className="ghost" onClick={() => setSecrets([...secrets, { key: "", value: "" }])}>
              + Add secret
            </button>
          </fieldset>
          <label>
            Build args <span className="muted">one per line, [component:]KEY=VALUE</span>
            <textarea rows={3} value={buildArgs} onChange={(e) => setBuildArgs(e.target.value)} />
          </label>
          {create.error && <div className="state state-error">{create.error.message}</div>}
          <button className="primary" disabled={create.isPending}>
            {create.isPending ? "Starting…" : "Deploy"}
          </button>
        </form>
      </aside>
    </>
  );
};

/** `yon project create` as a form, into one platform. Submit lands on the Job's Deploy page. */
export const NewProject = ({ platform, onClose }: { platform: string; onClose: () => void }) => {
  const navigate = useNavigate();
  const client = useQueryClient();
  const [name, setName] = useState("");
  const create = useMutation({
    mutationFn: (n: string) => api<{ id: string }>("/api/projects", { method: "POST", body: JSON.stringify({ name: n, platform }) }),
    onSuccess: ({ id }) => {
      client.invalidateQueries({ queryKey: ["deploys"] });
      navigate({ to: "/deploys/$id", params: { id } });
    },
  });
  const submit = (e: FormEvent) => {
    e.preventDefault();
    create.mutate(name.trim());
  };

  return (
    <>
      <div className="scrim" onClick={onClose} />
      <aside className="panel" aria-label="New project">
        <div className="panel-head">
          <h2>New project in {platform}</h2>
          <button className="icon-btn" onClick={onClose} aria-label="Close">
            ✕
          </button>
        </div>
        <form className="form" onSubmit={submit}>
          <label>
            Name
            <input required pattern="[a-z0-9]([a-z0-9-]*[a-z0-9])?" value={name} onChange={(e) => setName(e.target.value)} placeholder="shop" />
          </label>
          <div className="muted">Its own namespace, quota and network policies. ArgoCD creates them a minute or two after the Job pushes.</div>
          {create.error && <div className="state state-error">{create.error.message}</div>}
          <button className="primary" disabled={create.isPending}>
            {create.isPending ? "Starting…" : "Create"}
          </button>
        </form>
      </aside>
    </>
  );
};

export const DeployPage = () => {
  const { id } = useParams({ from: "/deploys/$id" });
  const deploy = useDeploy(id);
  const d = deploy.data;
  const active = !d || d.status === "Pending" || d.status === "Running";
  const logs = useDeployLogs(id, active);

  return (
    <div className="page">
      <PageHeader title={d?.service ?? "Deploy"}>{d && <StatusText v={deployVerdict[d.status]}>{d.status}</StatusText>}</PageHeader>
      <Loadable query={deploy}>
        {d && (
          <dl className="info info-flat">
            <dt>Deploy</dt>
            <dd>
              <code>{d.id}</code>
            </dd>
            <dt>Requested by</dt>
            <dd>{d.requestedBy}</dd>
            <dt>Started</dt>
            <dd>
              {ago(d.started)} · {duration(d.started, d.finished)}
            </dd>
            {d.project && (
              <>
                <dt>Service</dt>
                <dd>
                  <Link to="/projects/$project" params={{ project: d.project }} search={{ svc: d.service }}>
                    {d.project}/{d.service}
                  </Link>
                </dd>
              </>
            )}
          </dl>
        )}
        <h3>Log</h3>
        <pre className="log">{logs.data || (logs.isPending ? "Loading…" : "No output yet.")}</pre>
      </Loadable>
    </div>
  );
};
