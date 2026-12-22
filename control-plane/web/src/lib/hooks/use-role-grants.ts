import { roleGrantsApi, type GrantScope } from "@/lib/api/role-grants";
import { errorMessage } from "@/lib/errors";
import type { IAMNodeType } from "@/types/api";
import { useInvalidatingMutation } from "./use-invalidating-mutation";

/** The IAM node type of a scope; folders keep their wire name there. */
export function grantScopeNodeType(scope: GrantScope): IAMNodeType {
  return scope.type === "folder" ? "organizational_unit" : "project";
}

function membersKey(scope: GrantScope) {
  return [
    scope.type === "folder" ? "folder-members" : "project-members",
    scope.id,
  ] as const;
}

export function useGrantUserRole(scope: GrantScope) {
  return useInvalidatingMutation(
    ({ userEmail, role }: { userEmail: string; role: string }) =>
      roleGrantsApi.grantUser(scope, userEmail, role),
    () => [membersKey(scope)]
  );
}

export function useUpdateUserRole(scope: GrantScope) {
  return useInvalidatingMutation(
    ({ userId, role }: { userId: string; role: string }) =>
      roleGrantsApi.updateUserRole(scope, userId, role),
    () => [membersKey(scope), ["permissions"]]
  );
}

export function useRevokeUserRole(scope: GrantScope) {
  return useInvalidatingMutation(
    (userId: string) => roleGrantsApi.revokeUser(scope, userId),
    () => [membersKey(scope), ["permissions"]]
  );
}

export function useGrantGroupRole(scope: GrantScope) {
  return useInvalidatingMutation(
    ({ groupId, role }: { groupId: string; role: string }) =>
      roleGrantsApi.grantGroup(scope, groupId, role),
    () => [membersKey(scope), ["permissions"]]
  );
}

export function useRevokeGroupRole(scope: GrantScope) {
  return useInvalidatingMutation(
    (groupId: string) => roleGrantsApi.revokeGroup(scope, groupId),
    () => [membersKey(scope), ["permissions"]]
  );
}

/** Turns an API error into a role-management-friendly message. */
export function roleGrantErrorMessage(
  scope: GrantScope,
  error: unknown,
  fallback: string
): string {
  return errorMessage(error, fallback, {
    forbidden: `You need the ${scope.type} admin role to manage access.`,
  });
}
