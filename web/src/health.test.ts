import { expect, test } from "vitest";
import { serviceVerdict, verdict, worst } from "./health";
import type { Service } from "./api";

test("worst picks the most severe verdict", () => {
  expect(worst(["ok", "progressing", "warn"])).toBe("warn");
  expect(worst(["ok", "crit", "warn"])).toBe("crit");
  expect(worst([])).toBe("unknown");
});

test("verdict reads health, sync and flags", () => {
  expect(verdict({ health: "Healthy", sync: "Synced" })).toBe("ok");
  expect(verdict({ health: "Healthy", sync: "OutOfSync" })).toBe("warn");
  expect(verdict({ health: "Degraded", sync: "Synced" })).toBe("crit");
  expect(verdict({ health: "Healthy", sync: "Synced", flags: [{ severity: "crit", reason: "crash loop" }] })).toBe("crit");
  expect(verdict({ health: "Progressing", sync: "Synced" })).toBe("progressing");
});

test("a waiting pod under a Healthy app is a warning", () => {
  const s: Service = {
    name: "a",
    platform: "yon",
    project: "a",
    dir: "services/a",
    namespace: "a",
    instances: [{ app: "a", env: "dev", sync: "Synced", health: "Healthy" }],
    pods: [{ name: "a-1", phase: "Running", ready: false, restarts: 4, reason: "CrashLoopBackOff" }],
  };
  expect(serviceVerdict(s)).toBe("warn");
});
