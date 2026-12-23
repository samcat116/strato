// Project membership and workload grants. User and group grants are written
// through `roleGrantsApi`, which folders share.

import { api } from "./client";
import type {
  GrantWriteResponse,
  ProjectMembers,
  ProjectRole,
  ProjectVMPrincipal,
  VMProjectGrantResponse,
} from "@/types/api";

export const projectMembersApi = {
  list(projectId: string, signal?: AbortSignal): Promise<ProjectMembers> {
    return api.get<ProjectMembers>(`/api/projects/${projectId}/members`, undefined, signal);
  },

  listVMPrincipals(projectId: string, signal?: AbortSignal): Promise<ProjectVMPrincipal[]> {
    return api.get<ProjectVMPrincipal[]>(
      `/api/projects/${projectId}/vm-principals`, undefined, signal
    );
  },

  getVMProjectGrant(vmId: string, signal?: AbortSignal): Promise<VMProjectGrantResponse> {
    return api.get<VMProjectGrantResponse>(`/api/vms/${vmId}/project-grant`, undefined, signal);
  },

  grantWorkload(
    projectId: string,
    registrationId: string,
    role: ProjectRole
  ): Promise<GrantWriteResponse> {
    return api.put(
      `/api/projects/${projectId}/workload-grants/${registrationId}`,
      { role }
    );
  },

  revokeWorkload(projectId: string, registrationId: string): Promise<void> {
    return api.delete(
      `/api/projects/${projectId}/workload-grants/${registrationId}`
    );
  },
};
