import { expect, test } from "vitest";
import { inWords } from "./schedule";

test.each([
  ["*/10 * * * *", "Every 10 minutes"],
  ["5 * * * *", "Every hour at :05"],
  ["30 */2 * * *", "Every 2 hours at :30"],
  ["0 6 * * *", "Every day at 06:00"],
  ["0 7 * * 1", "Every Monday at 07:00"],
  ["0 7 * * 7", "Every Sunday at 07:00"],
  ["0 7 1 * *", "Monthly on day 1 at 07:00"],
])("%s reads as %s", (cron, words) => expect(inWords(cron)).toBe(words));

test.each(["0 9-17 * * *", "0 7 1 * 1", "0 0 1 1 *", "0 7 * * 1-5", "@daily"])("%s stays cron", (cron) => expect(inWords(cron)).toBe(cron));
