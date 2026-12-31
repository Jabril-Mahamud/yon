import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { createRootRoute, createRoute, createRouter, RouterProvider } from "@tanstack/react-router";

import { Layout } from "./layout";
import { Services } from "./services";
import { Deploys, PlatformPage, Platforms, ProjectPage } from "./pages";
import { DeployPage } from "./deploy";
import { Schedules } from "./schedules";
import "./styles.css";

const str = (v: unknown) => (typeof v === "string" ? v : undefined);

// ponytail: code-based routes. A handful of screens don't need the file-route plugin and its codegen.
const root = createRootRoute({ component: Layout });
const platforms = createRoute({ getParentRoute: () => root, path: "/", component: Platforms });
const platform = createRoute({ getParentRoute: () => root, path: "/platforms/$platform", component: PlatformPage });
// The detail panel lives in the search params, so a service link survives a reload.
const project = createRoute({
  getParentRoute: () => root,
  path: "/projects/$project",
  validateSearch: (s: Record<string, unknown>): { svc?: string } => ({ svc: str(s.svc) }),
  component: ProjectPage,
});
const services = createRoute({
  getParentRoute: () => root,
  path: "/services",
  validateSearch: (s: Record<string, unknown>): { svc?: string; project?: string; q?: string; filter?: string } => ({
    svc: str(s.svc),
    project: str(s.project),
    q: str(s.q),
    filter: str(s.filter),
  }),
  component: Services,
});
const deploys = createRoute({ getParentRoute: () => root, path: "/deploys", component: Deploys });
const deploy = createRoute({ getParentRoute: () => root, path: "/deploys/$id", component: DeployPage });
const schedules = createRoute({ getParentRoute: () => root, path: "/schedules", component: Schedules });

export const router = createRouter({ routeTree: root.addChildren([platforms, platform, project, services, deploys, deploy, schedules]) });

declare module "@tanstack/react-router" {
  interface Register {
    router: typeof router;
  }
}

// Every read polls: the cluster is the store, there's nothing to push from.
const queries = new QueryClient({ defaultOptions: { queries: { refetchInterval: 10_000, retry: 1 } } });

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <QueryClientProvider client={queries}>
      <RouterProvider router={router} />
    </QueryClientProvider>
  </StrictMode>,
);
