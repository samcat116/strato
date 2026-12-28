// Authorization ("can I?") API endpoint

import type { components } from "@/types/openapi";
import { api } from "./client";
import type {
  ActionCheckItem,
  ActionCheckResponse,
} from "@/types/api";

// The Swift IAM registry also supports service accounts and workloads.
export type CheckPrincipal = {
  type: components["schemas"]["IAMPrincipalType"] | "service_account" | "workload";
  id: string;
};

export const authorizationApi = {
  /**
   * Ask the backend which of the canonical action/node checks the caller passes.
   * Returns a map keyed by each check's `key`.
   */
  check(
    checks: ActionCheckItem[],
    signal?: AbortSignal,
    principal?: CheckPrincipal
  ): Promise<ActionCheckResponse> {
    return api.post<ActionCheckResponse>(
      "/api/authorization/check",
      {
        checks,
        ...(principal && { principal }),
      },
      signal
    );
  },

  /** The API caps one decision batch at 50; split larger tables transparently. */
  async checkMany(
    checks: ActionCheckItem[],
    signal?: AbortSignal
  ): Promise<ActionCheckResponse> {
    const batches: ActionCheckItem[][] = [];
    for (let offset = 0; offset < checks.length; offset += 50) {
      batches.push(checks.slice(offset, offset + 50));
    }
    const responses = await Promise.all(
      batches.map((batch) => authorizationApi.check(batch, signal))
    );
    return {
      results: Object.assign({}, ...responses.map((response) => response.results)),
    };
  },
};
