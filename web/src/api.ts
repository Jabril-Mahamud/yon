// Shapes from cmd/yon/internal (see /api/openapi.json).
export type Flag = { severity: "crit" | "warn"; reason: string };
export type Instance = {
  app: string;
  env: string;
  sync: string;
  health: string;
  tags?: string[];
  url?: string;
  flags?: Flag[];
};
export type Pod = { name: string; phase: string; ready: boolean; restarts: number; reason?: string };
export type Service = {
  name: string;
  platform: string;
  project: string;
  dir: string;
  namespace: string;
  group?: string;
  instances: Instance[];
  pods?: Pod[];
};
export type App = { name: string; sync: string; health: string; flags?: Flag[] };
export type Status = { services: Service[]; platform: App[]; otherUrls?: Record<string, string> };
export type Project = { name: string; platform: string; services: number; peak?: string; peakUse: number; flags?: Flag[]; platformService?: boolean; groups?: Record<string, string> };
export type Platform = { name: string; services: number; projects: Project[] };
export type Deploy = {
  id: string;
  service: string;
  project?: string;
  status: "Pending" | "Running" | "Succeeded" | "Failed";
  requestedBy: string;
  started?: string;
  finished?: string;
};
export type Schedule = {
  name: string;
  namespace: string;
  platform: string;
  project: string;
  cron: string;
  timeZone?: string;
  status: "Failed" | "Running" | "Waiting" | "Suspended" | "Succeeded";
  lastRun?: string;
  lastSuccess?: string;
};
/** Two projects can each have a "web": match the project too. Platform services' deploys carry none. */
export const isDeployOf = (d: Deploy, s: Service) => d.service === s.name && (!d.project || d.project === s.project);
export type DeployRequest = {
  repo: string;
  name?: string;
  project?: string;
  postgres: boolean;
  secrets: Record<string, string>;
  buildArgs: string[];
};
/** What `yon add` would detect in a repo (GET /api/repo-needs). */
export type Needs = { postgres: boolean; postgresFrom?: string; secrets: string[] };
export type Me = { user: string; groups: string[]; admin: boolean; roles: Record<string, string>; deploysEnabled: boolean; site: string };

export class ApiError extends Error {
  constructor(
    readonly status: number,
    message: string,
  ) {
    super(message);
  }
}

/** Same origin in every cluster: oauth2-proxy's session cookie rides along. */
export const api = async <T>(path: string, init?: RequestInit): Promise<T> => {
  const res = await fetch(path, { ...init, headers: { "Content-Type": "application/json", ...init?.headers } });
  const body = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(res.status, body.error ?? res.statusText);
  return body as T;
};
