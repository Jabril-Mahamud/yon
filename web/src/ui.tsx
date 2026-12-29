import type { ReactNode } from "react";
import { verdictLabel, type Verdict } from "./health";

export const Dot = ({ v }: { v: Verdict }) => <span className={`dot dot-${v}`} aria-hidden />;

export const StatusText = ({ v, children }: { v: Verdict; children?: ReactNode }) => (
  <span className={`status status-${v}`}>
    <Dot v={v} />
    {children ?? verdictLabel[v]}
  </span>
);

export const PageHeader = ({ title, children }: { title: string; children?: ReactNode }) => (
  <header className="page-header">
    <h1>{title}</h1>
    {children}
  </header>
);

export const Search = ({ value, onChange, placeholder }: { value: string; onChange: (v: string) => void; placeholder: string }) => (
  <label className="search">
    <svg viewBox="0 0 24 24" aria-hidden>
      <circle cx="11" cy="11" r="7" />
      <path d="m20 20-4-4" />
    </svg>
    <input value={value} onChange={(e) => onChange(e.target.value)} placeholder={placeholder} />
  </label>
);

/** Loading, error and empty states, so every screen handles them the same way. */
export const Loadable = ({ query, empty, children }: { query: { isPending: boolean; error: Error | null }; empty?: boolean; children: ReactNode }) => {
  if (query.isPending) return <div className="state">Loading…</div>;
  if (query.error) return <div className="state state-error">Couldn't load: {query.error.message}</div>;
  if (empty) return <div className="state">Nothing here yet.</div>;
  return <>{children}</>;
};

export const ago = (iso?: string) => {
  if (!iso) return "—";
  const s = Math.round((Date.now() - new Date(iso).getTime()) / 1000);
  if (s < 60) return `${s}s ago`;
  if (s < 3600) return `${Math.round(s / 60)}m ago`;
  if (s < 86400) return `${Math.round(s / 3600)}h ago`;
  return new Date(iso).toLocaleDateString();
};

export const duration = (from?: string, to?: string) => {
  if (!from) return "—";
  const s = Math.round(((to ? new Date(to) : new Date()).getTime() - new Date(from).getTime()) / 1000);
  return s < 60 ? `${s}s` : `${Math.floor(s / 60)}m ${s % 60}s`;
};
