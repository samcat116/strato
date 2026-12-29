import { useEffect, useState } from "react";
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

/** The account an email address belongs to, looked up shortly after typing ends. */
export function useInvitableAccount(orgId: string, email: string) {
  const [settled, setSettled] = useState(email);
  useEffect(() => {
    const timer = setTimeout(() => setSettled(email), 400);
    return () => clearTimeout(timer);
  }, [email]);
  const query = useQuery({
    queryKey: ["organization-invitable-account", orgId, settled],
    queryFn: ({ signal }) => organizationsApi.invitableAccount(orgId, settled, signal),
    enabled: /^\S+@\S+\.\S+$/.test(settled),
    retry: false,
    // An address can move to another account at any time.
    staleTime: 0,
    gcTime: 0,
  });
  // Never the account of an address typed earlier.
  return settled === email ? query : { data: undefined, error: null };
}

export function useAddOrganizationMember(orgId: string) {
  return useInvalidatingMutation(
    ({ role, ...invitee }: { userEmail: string; username: string; accountID: string; role: string | null }) =>
      organizationsApi.addMember(orgId, invitee, role),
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
