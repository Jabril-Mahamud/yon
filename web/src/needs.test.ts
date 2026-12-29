import { expect, test } from "vitest";
import { mergeNeeds, sendable } from "./needs";

test("mergeNeeds adds detected keys once, keeping what the user typed", () => {
  const typed = [{ key: "STRIPE_KEY", value: "sk_live" }];
  expect(mergeNeeds(typed, ["STRIPE_KEY", "SENTRY_DSN"])).toEqual([
    { key: "STRIPE_KEY", value: "sk_live" },
    { key: "SENTRY_DSN", value: "", detected: true },
  ]);
});

test("sendable drops rows without a key or a value (an empty one is skipped, like yon add)", () => {
  expect(sendable([{ key: "A", value: "1" }, { key: "B", value: "" }, { key: "", value: "x" }])).toEqual({ A: "1" });
});
