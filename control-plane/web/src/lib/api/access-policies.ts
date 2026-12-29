// Policies: what is allowed or blocked, for whom, where and until when.
// `/api/iam/policies` in `iam.ts` is for custom policies written in Cedar.

import { api } from "./client";
import { listAllPages } from "./pagination";
import type {
  AccessPolicy,
  AccessPolicyCreateRequest,
  AccessPolicyLookupResponse,
  AccessPolicyPreview,
  AccessPolicyPreviewRequest,
  AccessPolicyUpdateRequest,
  AccessPolicyUsage,
} from "@/types/api";

/** Which policies to list: one organization's, a place's, or those that reach someone. */
export type AccessPolicyScope =
  | { organization: string }
  | { where: string }
  | { who: string };

export const accessPoliciesApi = {
  /** With `where`, also the policies set above the place, because they reach it. */
  list(scope: AccessPolicyScope, signal?: AbortSignal): Promise<AccessPolicy[]> {
    return listAllPages<AccessPolicy>(
      "/api/policies",
      "where" in scope ? { ...scope, inherited: "true" } : { ...scope },
      signal
    );
  },

  get(id: string, signal?: AbortSignal): Promise<AccessPolicy> {
    return api.get<AccessPolicy>(`/api/policies/${id}`, undefined, signal);
  },

  usage(id: string, signal?: AbortSignal): Promise<AccessPolicyUsage> {
    return api.get<AccessPolicyUsage>(`/api/policies/${id}/usage`, undefined, signal);
  },

  create(data: AccessPolicyCreateRequest): Promise<AccessPolicy> {
    return api.post<AccessPolicy>("/api/policies", data);
  },

  update(id: string, data: AccessPolicyUpdateRequest): Promise<AccessPolicy> {
    return api.patch<AccessPolicy>(`/api/policies/${id}`, data);
  },

  delete(id: string): Promise<void> {
    return api.delete(`/api/policies/${id}`);
  },

  /** Stops managing a policy from files. It stays as it is. */
  detach(id: string): Promise<AccessPolicy> {
    return api.post<AccessPolicy>(`/api/policies/${id}/detach`);
  },

  /** Refuses whatever saving would refuse. */
  preview(data: AccessPolicyPreviewRequest, signal?: AbortSignal): Promise<AccessPolicyPreview> {
    return api.post<AccessPolicyPreview>("/api/policies/preview", data, signal);
  },

  /** The IDs behind names such as `vm/billing/web-1`, in the same order. */
  lookUp(
    organizationId: string,
    names: { who?: string[]; where?: string[] },
    signal?: AbortSignal
  ): Promise<AccessPolicyLookupResponse> {
    return api.post<AccessPolicyLookupResponse>(
      "/api/policies/lookup",
      { organizationId, ...names },
      signal
    );
  },
};
