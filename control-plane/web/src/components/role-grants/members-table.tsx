"use client";

import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { formatDate } from "@/lib/format-time";

import { confirmAction } from "@/providers/confirmation-provider";

import { useState } from "react";
import { Trash2 } from "lucide-react";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import {
  grantScopeNodeType,
  useRevokeUserRole,
  useUpdateUserRole,
  useBindableRoles,
  roleGrantErrorMessage,
} from "@/lib/hooks";
import type { GrantScope } from "@/lib/api/role-grants";
import { toast } from "sonner";
import { warnAboutGrantCeilings } from "@/lib/grant-ceilings";
import type { RoleGrantUser } from "@/types/api";

interface MembersTableProps {
  scope: GrantScope;
  members: RoleGrantUser[];
  isLoading?: boolean;
  canManage: boolean;
}

export function MembersTable({
  scope,
  members,
  isLoading,
  canManage,
}: MembersTableProps) {
  const revoke = useRevokeUserRole(scope);
  const updateRole = useUpdateUserRole(scope);
  const { data: roles = [], isLoading: rolesLoading } = useBindableRoles(
    grantScopeNodeType(scope),
    // Only someone who can change roles may list the ones to pick from.
    canManage ? scope.id : ""
  );
  const [pendingId, setPendingId] = useState<string | null>(null);

  const handleRevoke = async (member: RoleGrantUser) => {
    if (
      !await confirmAction(
        `Remove ${member.displayName || member.username} from this ${scope.type}?`
      )
    ) {
      return;
    }
    setPendingId(member.userId);
    try {
      await revoke.mutateAsync(member.userId);
      toast.success(`Removed ${member.displayName || member.username}`);
    } catch (error) {
      toast.error(roleGrantErrorMessage(scope, error, "Failed to remove member"));
    } finally {
      setPendingId(null);
    }
  };

  const handleRoleChange = async (member: RoleGrantUser, role: string) => {
    if (role === member.role) return;
    setPendingId(member.userId);
    const roleName = roles.find((candidate) => candidate.id === role)?.name ?? role;
    try {
      const result = await updateRole.mutateAsync({ userId: member.userId, role });
      toast.success(`Updated ${member.displayName || member.username} to ${roleName}`);
      warnAboutGrantCeilings(
        result,
        `${member.displayName || member.username}'s ${roleName} role`
      );
    } catch (error) {
      toast.error(roleGrantErrorMessage(scope, error, "Failed to update role"));
    } finally {
      setPendingId(null);
    }
  };

  return (
    <ResourceTable
      columns={["User", "Role", "Added"]}
      isLoading={isLoading}
      isEmpty={members.length === 0}
      emptyMessage={`No members have a direct role on this ${scope.type} yet.`}
      hasActions={canManage}
    >
      {members.map((member) => {
        const isPending = pendingId === member.userId;
        return (
          <TableRow key={member.userId}>
            <TableCell>
              <div className="flex flex-col">
                <span className="font-medium text-foreground flex items-center gap-2">
                  {member.displayName || member.username}
                  {member.external && (
                    <Badge
                      variant="outline"
                      className="border-warning/60 bg-warning/10 text-warning"
                      title={`This user is not a member of the ${scope.type}'s organization`}
                    >
                      External
                    </Badge>
                  )}
                </span>
                <span className="text-sm text-muted-foreground">{member.email}</span>
              </div>
            </TableCell>
            <TableCell>
              {canManage ? (
                <Select
                  value={member.role}
                  onValueChange={(role) =>
                    handleRoleChange(member, role)
                  }
                  disabled={isPending || rolesLoading}
                >
                  <SelectTrigger className="w-32 bg-background border-border text-foreground">
                    <SelectValue placeholder={member.roleDisplayName} />
                  </SelectTrigger>
                  <SelectContent className="bg-card border-border">
                    {roles.map((role) => (
                      <SelectItem
                        key={role.id}
                        value={role.id}
                        className="text-foreground focus:bg-accent focus:text-accent-foreground"
                      >
                        {role.name}
                      </SelectItem>
                    ))}
                  </SelectContent>
                </Select>
              ) : (
                <Badge
                  variant="secondary"
                  className="bg-muted text-foreground"
                >
                  {member.roleDisplayName}
                </Badge>
              )}
            </TableCell>
            <TableCell className="text-muted-foreground text-sm">
              {member.grantedAt
                ? formatDate(member.grantedAt)
                : "—"}
              {member.expiresAt && (
                <div className="text-xs text-warning">
                  Expires {formatDate(member.expiresAt)}
                </div>
              )}
            </TableCell>
            {canManage && (
              <TableCell className="text-right">
                <RowAction
                  icon={Trash2}
                  label={`Remove ${member.displayName || member.username}`}
                  title="Remove"
                  onClick={() => handleRevoke(member)}
                  destructive
                  busy={isPending}
                />
              </TableCell>
            )}
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
