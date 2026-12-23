/** The roles every installation has. Mirrors `IAMRole.seededID` in the control plane. */
const SEEDED_ROLE_NAMES: Record<string, string> = {
  "00000000-0000-0000-0000-000000000001": "Viewer",
  "00000000-0000-0000-0000-000000000002": "Operator",
  "00000000-0000-0000-0000-000000000003": "Editor",
  "00000000-0000-0000-0000-000000000004": "Admin",
};

/**
 * A short label for the viewer's role on an organization, which the API gives
 * only as an id. Null is a member without a role.
 */
export function organizationRoleLabel(roleId: string | null | undefined): string {
  if (!roleId) return "Member";
  return SEEDED_ROLE_NAMES[roleId.toLowerCase()] ?? "Custom role";
}
