import { api } from "./client";
import type { IAMActionCatalogResponse } from "@/types/api";

export const iamApi = {
  /** Every action that a policy can name. */
  listActions(signal?: AbortSignal): Promise<IAMActionCatalogResponse> {
    return api.get<IAMActionCatalogResponse>("/api/iam/actions", undefined, signal);
  },
};
