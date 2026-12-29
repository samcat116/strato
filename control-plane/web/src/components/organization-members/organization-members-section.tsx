"use client";

import { useState } from "react";
import { Plus, UserMinus } from "lucide-react";
import { toast } from "sonner";

import { PageActions } from "@/components/layout/org-access-page";
import { PoliciesAction } from "@/components/policies";
import { CarriedLabels } from "@/components/metadata";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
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
import {
  useLeaveOrganization,
  useOrganizationMembers,
  useRemoveOrganizationMember,
} from "@/lib/hooks";
import { useAuth, useOrganization } from "@/providers";
import { confirmAction } from "@/providers/confirmation-provider";
import type { OrganizationMember } from "@/types/api";
import { OrganizationInvitations } from "./organization-invitations";
import { AddOrganizationMemberDialog } from "./add-organization-member-dialog";

const memberName = (member: OrganizationMember) =>
  member.displayName || member.username;

const searchText = (member: OrganizationMember) =>
  `${member.displayName} ${member.username} ${member.email}`;

/** The people in an organization. What they may do is in the policies. */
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
  // Inviting people is one permission, giving and taking access another.
  const { permissions } = usePermissions([
    {
      key: "set_policy",
      action: "iam:setPolicy",
      node: { type: "organization", id: orgId },
    },
  ]);
  // Only those who may read groups are told what comes from them.
  const showsLabels = members.some((member) => member.labels !== undefined);
  const canSetAccess = canManage && (permissions.set_policy ?? false);
  const removeMember = useRemoveOrganizationMember(orgId);
  const leaveOrganization = useLeaveOrganization(orgId);
  const list = useResourceList(members, searchText);
  const [addOpen, setAddOpen] = useState(false);
  const [busyId, setBusyId] = useState<string | null>(null);

  const isSelf = (member: OrganizationMember) => member.id === user?.id;

  const leave = async (member: OrganizationMember) => {
    if (
      !(await confirmAction(
        "Leave this organization? You lose your groups and leave every policy in it."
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
        `Remove ${memberName(member)} from this organization? They lose their groups and leave every policy in it.`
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
        {!canSetAccess && (
          <p className="mb-4 text-sm text-muted-foreground">
            {canManage
              ? "You can invite people without access. Only administrators can give access and remove members."
              : "Only administrators can invite and remove members."}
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
          columns={showsLabels ? ["User", "Labels", "Joined"] : ["User", "Joined"]}
          isLoading={query.isLoading}
          isEmpty={list.pageItems.length === 0}
          emptyMessage="No members match your search."
        >
          {list.pageItems.map((member) => {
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
                {showsLabels && (
                  <TableCell>
                    <CarriedLabels labels={member.labels ?? []} />
                  </TableCell>
                )}
                <TableCell className="text-muted-foreground">
                  {member.joinedAt ? formatDate(member.joinedAt) : "—"}
                </TableCell>
                <TableCell className="text-right">
                  <PoliciesAction type="user" id={member.id} name={memberName(member)} />
                  {canSetAccess && (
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
                  )}
                </TableCell>
              </TableRow>
            );
          })}
        </ResourceTable>
      </CardContent>

      {addOpen && (
        <AddOrganizationMemberDialog
          orgId={orgId}
          canGiveAccess={canSetAccess}
          onClose={() => setAddOpen(false)}
        />
      )}
    </Card>
  );
}
