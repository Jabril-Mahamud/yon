import { expect, test } from "vitest";
import { isDeployOf, type Deploy, type Service } from "./api";

test("a deploy belongs to the service of its own project", () => {
  const web = { name: "web", project: "shop" } as Service;
  const deploy = (service: string, project?: string) => ({ service, project }) as Deploy;
  expect(isDeployOf(deploy("web", "shop"), web)).toBe(true);
  expect(isDeployOf(deploy("web", "blog"), web)).toBe(false);
  expect(isDeployOf(deploy("web"), web)).toBe(true);
  expect(isDeployOf(deploy("api", "shop"), web)).toBe(false);
});
