import type { Verdict } from "./health";

export const scheduleVerdict = { Failed: "crit", Running: "progressing", Waiting: "unknown", Suspended: "unknown", Succeeded: "ok" } as const satisfies Record<string, Verdict>;

const days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const num = /^\d+$/;

/** The common cron shapes in words. Anything else stays cron: a wrong sentence is worse. */
export const inWords = (cron: string): string => {
  const [min, hour, date, month, day, ...rest] = cron.trim().split(/\s+/);
  if (!day || rest.length || month !== "*") return cron;
  const daily = date === "*" && day === "*";
  const every = /^\*\/(\d+)$/;
  if (daily && hour === "*" && every.test(min)) return `Every ${every.exec(min)![1]} minutes`;
  if (!num.test(min)) return cron;
  const mm = min.padStart(2, "0");
  if (daily && hour === "*") return `Every hour at :${mm}`;
  if (daily && every.test(hour)) return `Every ${every.exec(hour)![1]} hours at :${mm}`;
  if (!num.test(hour)) return cron;
  const at = `${hour.padStart(2, "0")}:${mm}`;
  if (daily) return `Every day at ${at}`;
  if (date === "*" && num.test(day) && days[Number(day) % 7]) return `Every ${days[Number(day) % 7]} at ${at}`;
  if (day === "*" && num.test(date)) return `Monthly on day ${date} at ${at}`;
  return cron;
};
