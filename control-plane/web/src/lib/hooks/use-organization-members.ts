import { useQuery } from "@tanstack/react-query";
import { organizationsApi } from "@/lib/api/organizations";
import { useInvalidatingMutation } from "./use-invalidating-mutation";

export function useOrganizationMembers(orgId: string) {
  return useQuery({
    queryKey: ["organization-members", orgId],
    queryFn: ({ signal }) => organizationsApi.listMembers(orgId, signal),
    enabled: !!orgId,
  });
}

export function useAddOrganizationMember(orgId: string) {
  return useInvalidatingMutation(
    ({ userEmail, role }: { userEmail: string; role: string | null }) =>
      organizationsApi.addMember(orgId, userEmail, role),
    () => [["organization-invitations", orgId]]
  );
}

export function useUpdateOrganizationMemberRole(orgId: string) {
  return useInvalidatingMutation(
    ({ userId, role }: { userId: string; role: string | null }) =>
      organizationsApi.updateMemberRole(orgId, userId, role),
    () => [["organization-members", orgId], ["permissions"]]
  );
}

/** For the viewer's own membership: afterwards they can't reload the members. */
export function useLeaveOrganization(orgId: string) {
  return useInvalidatingMutation(
    (userId: string) => organizationsApi.removeMember(orgId, userId),
    () => [["permissions"]]
  );
}

export function useRemoveOrganizationMember(orgId: string) {
  return useInvalidatingMutation(
    (userId: string) => organizationsApi.removeMember(orgId, userId),
    // Leaving also drops the user's groups and their roles below the organization.
    () => [
      ["organization-members", orgId],
      ["organization-groups"],
      ["group-members"],
      ["project-members"],
      ["folder-members"],
      ["permissions"],
    ]
  );
}
