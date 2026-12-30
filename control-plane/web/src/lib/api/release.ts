import { api } from "./client";
import type { components } from "@/types/openapi";

export type ReleaseStatus = components["schemas"]["ReleaseStatus"];

export const releaseApi = {
  // System administrators only.
  status(signal?: AbortSignal): Promise<ReleaseStatus> {
    return api.get<ReleaseStatus>("/api/release", undefined, signal);
  },
};
