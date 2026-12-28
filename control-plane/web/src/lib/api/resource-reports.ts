import type { components } from "@/types/openapi";
import { api } from "./client";

type Schemas = components["schemas"];
export type Inventory = Schemas["OrganizationResources"];
export type Summary = Schemas["OrganizationResourceSummary"];
// QuotaUsageService also returns project-wide load balancer counts on newer servers.
export type Usage = Schemas["QuotaUsage"] & {
  limits: { maxLoadBalancers?: number };
  reserved: { loadBalancers?: number };
  actual: { loadBalancers?: number };
};

export const resourceReportsApi = {
  inventory(orgId: string, signal?: AbortSignal) {
    return api.get<Inventory>(`/api/organizations/${orgId}/resources`, undefined, signal);
  },
  summary(orgId: string, signal?: AbortSignal) {
    return api.get<Summary>(`/api/organizations/${orgId}/resources/summary`, undefined, signal);
  },
  usage(quotaId: string, signal?: AbortSignal) {
    return api.get<Usage>(`/api/quotas/${quotaId}/usage`, undefined, signal);
  },
};
