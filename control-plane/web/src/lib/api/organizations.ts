// Organization API endpoints

import { api } from "./client";
import type {
  Organization,
  OrganizationMember,
  InvitableAccount,
  OrganizationInvitation,
  CreateOrganizationRequest,
  GrantWriteResponse,
  UpdateOrganizationRequest,
} from "@/types/api";

export const organizationsApi = {
  list(signal?: AbortSignal): Promise<Organization[]> {
    return api.get<Organization[]>("/api/organizations", undefined, signal);
  },

  // System-admin only: every organization, regardless of membership.
  listAll(signal?: AbortSignal): Promise<Organization[]> {
    return api.get<Organization[]>("/api/organizations/all", undefined, signal);
  },

  get(id: string, signal?: AbortSignal): Promise<Organization> {
    return api.get<Organization>(`/api/organizations/${id}`, undefined, signal);
  },

  create(data: CreateOrganizationRequest): Promise<Organization> {
    return api.post<Organization>("/api/organizations", data);
  },

  update(id: string, data: UpdateOrganizationRequest): Promise<Organization> {
    return api.put<Organization>(`/api/organizations/${id}`, data);
  },

  /** Refused while its projects hold VMs, sandboxes or Ceph storage access. */
  delete(id: string): Promise<void> {
    return api.delete(`/api/organizations/${id}`);
  },

  switch(id: string): Promise<void> {
    return api.post(`/api/organizations/${id}/switch`);
  },

  // Members
  listMembers(orgId: string, signal?: AbortSignal): Promise<OrganizationMember[]> {
    return api.get<OrganizationMember[]>(`/api/organizations/${orgId}/members`, undefined, signal);
  },

  listInvitations(orgId?: string, signal?: AbortSignal): Promise<OrganizationInvitation[]> {
    const base = orgId ? `/api/organizations/${orgId}` : "/api/organizations";
    return api.get(`${base}/invitations`, undefined, signal);
  },

  /** The account an invitation to this address would reach. */
  invitableAccount(orgId: string, email: string, signal?: AbortSignal): Promise<InvitableAccount> {
    return api.get(`/api/organizations/${orgId}/invitations/account`, { email }, signal);
  },

  acceptInvitation({ organizationID, id }: OrganizationInvitation): Promise<void> {
    return api.post(`/api/organizations/${organizationID}/invitations/${id}/accept`);
  },

  cancelInvitation({ organizationID, id }: OrganizationInvitation): Promise<void> {
    return api.delete(`/api/organizations/${organizationID}/invitations/${id}`);
  },

  /** Creates a pending invitation. The role applies only after acceptance. */
  addMember(
    orgId: string,
    invitee: { userEmail: string; username: string; accountID: string },
    role: string | null
  ): Promise<GrantWriteResponse> {
    return api.post(`/api/organizations/${orgId}/members`, { ...invitee, role });
  },

  updateMemberRole(
    orgId: string,
    userId: string,
    role: string | null
  ): Promise<GrantWriteResponse> {
    return api.patch(`/api/organizations/${orgId}/members/${userId}`, { role });
  },

  removeMember(orgId: string, userId: string): Promise<void> {
    return api.delete(`/api/organizations/${orgId}/members/${userId}`);
  },
};
