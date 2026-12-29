import type { Group, GroupManager, GroupMember } from "@/types/api";

/** What fills the group, in a word for its row. */
export function managerLabel({ type, provider, active }: GroupManager): string {
  const label = type === "scim" ? "Synced over SCIM" : `Filled by ${provider ?? "sign-in"}`;
  return active ? label : `${label}, off`;
}

/** What that means for whoever wants to change the group (#2003). */
export function managerNote({ type, provider, active }: GroupManager): string {
  if (type === "scim") {
    return active
      ? "Your identity provider keeps this group up to date over SCIM. Add and remove people there."
      : "This group was synced over SCIM. The organization has no working SCIM token now, so you can change its people here.";
  }
  const name = provider ?? "your identity provider";
  return active
    ? `People who sign in with ${name} join and leave this group as they sign in. Change their groups there. You can add others here.`
    : `This group was filled by sign-in with ${name}, which is off now, so you can change its people here.`;
}

/** Whether an administrator can take this person out by hand. */
export function isRemovable(group: Group, member: GroupMember): boolean {
  return !group.managedBy?.active || !member.source || member.source === "manual";
}

/** For someone in a filled group whom the provider didn't put there. */
export function sourceNote(group: Group, member: GroupMember): string | undefined {
  if (!group.managedBy || (member.source && member.source !== "manual")) return undefined;
  return member.source === "manual"
    ? "Added by hand"
    : "Not known if added by hand or by your provider";
}
