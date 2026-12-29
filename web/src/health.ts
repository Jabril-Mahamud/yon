import type { App, Instance, Service } from "./api";

/** One verdict per thing on screen, worst wins. Order matters: it's the sort order too. */
export type Verdict = "crit" | "warn" | "progressing" | "ok" | "unknown";
const rank: Verdict[] = ["crit", "warn", "progressing", "unknown", "ok"];

export const worst = (vs: Verdict[]): Verdict =>
  vs.length ? vs.reduce((a, b) => (rank.indexOf(a) <= rank.indexOf(b) ? a : b)) : "unknown";

/** ArgoCD health + sync + YON's flags (crit/warn) for one instance or app. */
export const verdict = (x: Pick<Instance | App, "health" | "sync" | "flags">): Verdict => {
  const flags = x.flags ?? [];
  if (flags.some((f) => f.severity === "crit") || x.health === "Degraded" || x.health === "Missing") return "crit";
  if (flags.length || x.sync === "OutOfSync") return "warn";
  if (x.health === "Progressing") return "progressing";
  if (x.health === "Healthy") return "ok";
  return "unknown";
};

export const serviceVerdict = (s: Service): Verdict => {
  const v = worst(s.instances.map(verdict));
  // A crash-looping pod can sit under an app ArgoCD still calls Healthy.
  return s.pods?.some((p) => p.reason) && v !== "crit" ? "warn" : v;
};

export const verdictLabel: Record<Verdict, string> = {
  crit: "Needs attention",
  warn: "Warning",
  progressing: "Progressing",
  ok: "Healthy",
  unknown: "Unknown",
};

export const deployVerdict = { Succeeded: "ok", Failed: "crit", Running: "progressing", Pending: "unknown" } as const satisfies Record<string, Verdict>;
