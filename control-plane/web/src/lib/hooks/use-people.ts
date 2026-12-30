import { useAuth } from "@/providers";
import { useOrganizationMembers } from "./use-organization-members";
import { useUsers } from "./use-users";

/**
 * The people whose names the viewer may know: every account for system
 * administrators, and otherwise the members of the organization. The list of
 * accounts gives anyone else only themselves.
 */
export function usePeople(organizationId: string | undefined, enabled = true) {
  const { user } = useAuth();
  const isSystemAdmin = !!user?.isSystemAdmin;
  const users = useUsers(enabled && isSystemAdmin);
  const members = useOrganizationMembers(enabled && !isSystemAdmin ? (organizationId ?? "") : "");
  return isSystemAdmin
    ? { data: users.data, isError: users.isError }
    : { data: members.data, isError: members.isError };
}
