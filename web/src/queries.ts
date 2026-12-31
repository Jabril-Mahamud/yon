import { useQuery } from "@tanstack/react-query";
import { api, ApiError, type Deploy, type Me, type Platform, type Project, type Schedule, type Status } from "./api";

export const useMe = () => useQuery({ queryKey: ["me"], queryFn: () => api<Me>("/api/me"), refetchInterval: false });
export const useStatus = () => useQuery({ queryKey: ["services"], queryFn: () => api<Status>("/api/services") });
export const useDeploys = () => useQuery({ queryKey: ["deploys"], queryFn: () => api<Deploy[]>("/api/deploys") });
export const useSchedules = () => useQuery({ queryKey: ["schedules"], queryFn: () => api<Schedule[]>("/api/schedules") });
export const usePlatforms = () => useQuery({ queryKey: ["platforms"], queryFn: () => api<Platform[]>("/api/platforms") });
export const usePlatform = (name: string) =>
  useQuery({ queryKey: ["platforms", name], queryFn: () => api<Platform>(`/api/platforms/${encodeURIComponent(name)}`) });
export const useProject = (name: string) =>
  useQuery({ queryKey: ["projects", name], queryFn: () => api<Project>(`/api/projects/${encodeURIComponent(name)}`) });
export const useDeploy = (id: string) =>
  useQuery({
    queryKey: ["deploys", id],
    queryFn: () => api<Deploy>(`/api/deploys/${encodeURIComponent(id)}`),
    refetchInterval: (q) => (q.state.data && !["Pending", "Running"].includes(q.state.data.status) ? false : 2_000),
  });
/** Plain text, not JSON: polled while the Job runs, then once more is enough. */
export const useDeployLogs = (id: string, active: boolean) =>
  useQuery({
    queryKey: ["deploys", id, "logs"],
    queryFn: async () => {
      const res = await fetch(`/api/deploys/${encodeURIComponent(id)}/logs`);
      if (!res.ok) throw new ApiError(res.status, res.statusText);
      return res.text();
    },
    refetchInterval: active ? 2_000 : false,
  });
