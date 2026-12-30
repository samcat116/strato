import { api } from "./client";
import type { components } from "@/types/openapi";

export type ReleaseStatus = components["schemas"]["ReleaseStatus"];
export type ReleaseHosts = components["schemas"]["ReleaseHosts"];
export type ReleaseHost = components["schemas"]["ReleaseHost"];

// System administrators only.
export const releaseApi = {
  status(signal?: AbortSignal): Promise<ReleaseStatus> {
    return api.get<ReleaseStatus>("/api/release", undefined, signal);
  },
  /** What the hosts said about an update, without asking them again. */
  hosts(signal?: AbortSignal): Promise<ReleaseHosts> {
    return api.get<ReleaseHosts>("/api/release/hosts", undefined, signal);
  },
  /** Asks every host what an update would change there. Changes nothing. */
  checkHosts(): Promise<ReleaseHosts> {
    return api.post<ReleaseHosts>("/api/release/actions/check-hosts");
  },
};
