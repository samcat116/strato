// Workload identity: who the machines of an organization are, and what vouches
// for them.

import { api } from "./client";
import type {
  WorkloadIdentity,
  WorkloadIdentityHost,
  WorkloadIdentityIssuer,
  WorkloadIdentityKind,
  WorkloadIdentityOverview,
  WorkloadIdentityPage,
} from "@/types/api";

export interface WorkloadIdentityFilters {
  search?: string;
  kind?: WorkloadIdentityKind;
  projectId?: string;
  /** One identity, whether or not the list would show it. */
  id?: string;
  /** Also VMs and sandboxes with neither a role nor a certificate. */
  includeIdle?: boolean;
}

export const workloadIdentityApi = {
  /** The trust domain's registration entries, node attestation, and trust bundle. */
  overview(signal?: AbortSignal): Promise<WorkloadIdentityOverview> {
    return api.get<WorkloadIdentityOverview>("/api/workload-identity", undefined, signal);
  },

  hosts(signal?: AbortSignal): Promise<WorkloadIdentityHost[]> {
    return api.get<WorkloadIdentityHost[]>("/api/workload-identity/hosts", undefined, signal);
  },

  list(
    organizationId: string,
    { search, kind, projectId, id, includeIdle }: WorkloadIdentityFilters,
    page: { limit: number; offset: number },
    signal?: AbortSignal
  ): Promise<WorkloadIdentityPage> {
    return api.get<WorkloadIdentityPage>(
      `/api/organizations/${organizationId}/workload-identities`,
      {
        limit: String(page.limit),
        offset: String(page.offset),
        ...(search && { search }),
        ...(kind && { kind }),
        ...(projectId && { projectId }),
        ...(id && { id }),
        ...(includeIdle && { includeIdle: "true" }),
      },
      signal
    );
  },

  issuer(organizationId: string, signal?: AbortSignal): Promise<WorkloadIdentityIssuer> {
    return api.get<WorkloadIdentityIssuer>(
      `/api/organizations/${organizationId}/workload-identities/issuer`,
      undefined,
      signal
    );
  },

  /** Turns the certificates of a VM or sandbox on or off. */
  setCertificate(identity: WorkloadIdentity, enabled: boolean): Promise<unknown> {
    const resource = identity.kind === "vm" ? "vms" : "sandboxes";
    return api.put(`/api/${resource}/${identity.resourceId}/certificate-issuance`, { enabled });
  },
};
