// Authorization ("can I?") API endpoint

import { api } from "./client";
import type {
  AccessExplanation,
  AccessPolicyName,
  ActionCheckItem,
  ActionCheckResponse,
} from "@/types/api";

/** Whose access to check. A VM or sandbox goes by its own ID. */
export type CheckPrincipal = AccessPolicyName;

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

  /** One answer about somebody else, with the policies behind it. */
  async explain(
    check: ActionCheckItem,
    principal: CheckPrincipal,
    signal?: AbortSignal
  ): Promise<{ allowed: boolean; explanation?: AccessExplanation }> {
    const { results, explanations } = await api.post<ActionCheckResponse>(
      "/api/authorization/check",
      { checks: [check], principal, explain: true },
      signal
    );
    return { allowed: results[check.key] ?? false, explanation: explanations?.[check.key] };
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
