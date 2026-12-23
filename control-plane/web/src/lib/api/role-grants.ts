// Role grants to users and groups. Projects and folders expose the same routes
// under their own path, so one client serves both.

import { api } from "./client";
import type { GrantWriteResponse } from "@/types/api";

/** The project or folder a role is granted on. */
export type GrantScope =
  | { type: "project"; id: string }
  | { type: "folder"; id: string; organizationId: string };

function basePath(scope: GrantScope): string {
  return scope.type === "project"
    ? `/api/projects/${scope.id}`
    : `/api/organizations/${scope.organizationId}/ous/${scope.id}`;
}

export const roleGrantsApi = {
  grantUser(
    scope: GrantScope,
    userEmail: string,
    role: string
  ): Promise<GrantWriteResponse> {
    return api.post(`${basePath(scope)}/members`, { userEmail, role });
  },

  updateUserRole(
    scope: GrantScope,
    userId: string,
    role: string
  ): Promise<GrantWriteResponse> {
    return api.patch(`${basePath(scope)}/members/${userId}`, { role });
  },

  revokeUser(scope: GrantScope, userId: string): Promise<void> {
    return api.delete(`${basePath(scope)}/members/${userId}`);
  },

  grantGroup(
    scope: GrantScope,
    groupID: string,
    role: string
  ): Promise<GrantWriteResponse> {
    return api.post(`${basePath(scope)}/groups`, { groupID, role });
  },

  revokeGroup(scope: GrantScope, groupId: string): Promise<void> {
    return api.delete(`${basePath(scope)}/groups/${groupId}`);
  },
};
