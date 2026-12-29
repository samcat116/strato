"use client";

import { useState } from "react";
import { Plus, UserMinus } from "lucide-react";
import { toast } from "sonner";

import { PageActions } from "@/components/layout/org-access-page";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { NativeSelect } from "@/components/ui/native-select";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  ResourceListControls,
  useResourceList,
} from "@/components/ui/resource-list-controls";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { errorMessage } from "@/lib/errors";
import { formatDate } from "@/lib/format-time";
import { warnAboutGrantCeilings } from "@/lib/grant-ceilings";
import {
  useBindableRoles,
  useLeaveOrganization,
  useOrganizationMembers,
  useRemoveOrganizationMember,
  useUpdateOrganizationMemberRole,
} from "@/lib/hooks";
import { useAuth, useOrganization } from "@/providers";
import { confirmAction } from "@/providers/confirmation-provider";
import type { OrganizationMember } from "@/types/api";
import { OrganizationInvitations } from "./organization-invitations";
import { AddOrganizationMemberDialog } from "./add-organization-member-dialog";

const NO_ROLE_LABEL = "No organization role";

const memberName = (member: OrganizationMember) =>
  member.displayName || member.username;

const searchText = (member: OrganizationMember) =>
  `${member.displayName} ${member.username} ${member.email} ${member.roleDisplayName ?? ""}`;

/** The people in an organization and the role each holds on it. */
export function OrganizationMembersSection({
  orgId,
  canManage,
}: {
  orgId: string;
  canManage: boolean;
}) {
  const { user } = useAuth();
  const { refresh, switchOrg } = useOrganization();
  const query = useOrganizationMembers(orgId);
  const members = query.data ?? [];
  // Inviting and removing people is one permission, their roles another.
  const { permissions } = usePermissions([
    {
      key: "set_policy",
      action: "iam:setPolicy",
      node: { type: "organization", id: orgId },
    },
  ]);
  const canSetRoles = canManage && (permissions.set_policy ?? false);
  // Only offered to admins, so nobody else needs the list.
  const { data: roles = [] } = useBindableRoles(
    "organization",
    canSetRoles ? orgId : ""
  );
  const updateRole = useUpdateOrganizationMemberRole(orgId);
  const removeMember = useRemoveOrganizationMember(orgId);
  const leaveOrganization = useLeaveOrganization(orgId);
  const list = useResourceList(members, searchText);
  const [addOpen, setAddOpen] = useState(false);
  const [busyId, setBusyId] = useState<string | null>(null);

  const isSelf = (member: OrganizationMember) => member.id === user?.id;

  const changeRole = async (member: OrganizationMember, roleId: string) => {
    const role = roles.find((candidate) => candidate.id === roleId);
    if (
      isSelf(member) &&
      !(await confirmAction(
        "Change your own role? You may lose the right to manage this organization."
      ))
    ) {
      return;
    }
    setBusyId(member.id);
    try {
      const result = await updateRole.mutateAsync({
        userId: member.id,
        role: roleId || null,
      });
      toast.success(
        role
          ? `${memberName(member)} now has the ${role.name} role`
          : `Removed ${memberName(member)}'s organization role`
      );
      if (role) {
        warnAboutGrantCeilings(
          result,
          `${memberName(member)}'s ${role.name} role`
        );
      }
    } catch (error) {
      toast.error(errorMessage(error, "Failed to change role"));
    } finally {
      setBusyId(null);
    }
  };

  const leave = async (member: OrganizationMember) => {
    if (
      !(await confirmAction(
        "Leave this organization? You lose your groups and every role you hold in it."
      ))
    ) {
      return;
    }
    setBusyId(member.id);
    try {
      await leaveOrganization.mutateAsync(member.id);
      toast.success("You left the organization");
    } catch (error) {
      toast.error(errorMessage(error, "Failed to leave the organization"));
      setBusyId(null);
      return;
    }
    // The server still has the organization they left as their current one, and
    // refuses new resources elsewhere until that changes.
    const next = (await refresh()).find((item) => item.id !== orgId);
    try {
      if (next) await switchOrg(next.id);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to switch organizations"));
    } finally {
      setBusyId(null);
    }
  };

  const remove = async (member: OrganizationMember) => {
    if (
      !(await confirmAction(
        `Remove ${memberName(member)} from this organization? They lose their groups and every role they hold in it.`
      ))
    ) {
      return;
    }
    setBusyId(member.id);
    try {
      await removeMember.mutateAsync(member.id);
      toast.success(`Removed ${memberName(member)}`);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to remove member"));
    } finally {
      setBusyId(null);
    }
  };

  return (
    <Card>
      {canManage && (
        <PageActions>
          <Button onClick={() => setAddOpen(true)}>
            <Plus />
            Invite Member
          </Button>
        </PageActions>
      )}
      <CardContent>
        {canManage && <OrganizationInvitations orgId={orgId} />}
        {!canSetRoles && (
          <p className="mb-4 text-sm text-muted-foreground">
            {canManage
              ? "You can invite people without a role. Changing roles and removing members needs the organization admin role."
              : "You need the organization admin role to add or remove members and change their roles."}
          </p>
        )}
        <QueryErrorNotice
          resource="members"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        <ResourceListControls label="members" {...list.controls} />
        <ResourceTable
          columns={["User", "Role", "Joined"]}
          isLoading={query.isLoading}
          isEmpty={list.pageItems.length === 0}
          emptyMessage="No members match your search."
          hasActions={canSetRoles}
        >
          {list.pageItems.map((member) => {
            // A role that can't be granted here any more still has to show.
            const isListed =
              !member.role || roles.some((role) => role.id === member.role);
            return (
              <TableRow key={member.id}>
                <TableCell>
                  <div className="flex items-center gap-2 font-medium text-foreground">
                    {memberName(member)}
                    {isSelf(member) && <Badge variant="outline">You</Badge>}
                  </div>
                  <div className="text-sm text-muted-foreground">
                    {member.email}
                  </div>
                </TableCell>
                <TableCell>
                  {canSetRoles ? (
                    <NativeSelect
                      aria-label={`Role of ${memberName(member)}`}
                      className="w-52"
                      value={member.role ?? ""}
                      disabled={busyId === member.id}
                      onChange={(event) =>
                        void changeRole(member, event.target.value)
                      }
                    >
                      <option value="">{NO_ROLE_LABEL}</option>
                      {!isListed && (
                        <option value={member.role ?? ""}>
                          {member.roleDisplayName ?? member.role}
                        </option>
                      )}
                      {roles.map((role) => (
                        <option key={role.id} value={role.id}>
                          {role.name}
                        </option>
                      ))}
                    </NativeSelect>
                  ) : member.roleDisplayName ? (
                    <Badge variant="secondary">{member.roleDisplayName}</Badge>
                  ) : (
                    <span className="text-muted-foreground">
                      {NO_ROLE_LABEL}
                    </span>
                  )}
                </TableCell>
                <TableCell className="text-muted-foreground">
                  {member.joinedAt ? formatDate(member.joinedAt) : "—"}
                </TableCell>
                {canSetRoles && (
                  <TableCell className="text-right">
                    <RowAction
                      icon={UserMinus}
                      label={`Remove ${memberName(member)}`}
                      title={
                        isSelf(member) ? "Leave organization" : "Remove member"
                      }
                      destructive
                      busy={busyId === member.id}
                      onClick={() =>
                        void (isSelf(member) ? leave(member) : remove(member))
                      }
                    />
                  </TableCell>
                )}
              </TableRow>
            );
          })}
        </ResourceTable>
      </CardContent>

      {addOpen && (
        <AddOrganizationMemberDialog
          orgId={orgId}
          roles={roles}
          onClose={() => setAddOpen(false)}
        />
      )}
    </Card>
  );
}
