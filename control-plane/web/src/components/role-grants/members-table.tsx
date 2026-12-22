"use client";

import { formatDate } from "@/lib/format-time";

import { confirmAction } from "@/providers/confirmation-provider";

import { useState } from "react";
import { Loader2, Trash2 } from "lucide-react";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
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

  if (isLoading) {
    return (
      <div className="space-y-2">
        {[...Array(3)].map((_, i) => (
          <Skeleton key={i} className="h-12 w-full bg-muted" />
        ))}
      </div>
    );
  }

  if (members.length === 0) {
    return (
      <div className="text-center py-8 text-muted-foreground">
        No members have a direct role on this {scope.type} yet.
      </div>
    );
  }

  return (
    <Table>
      <TableHeader className="bg-background">
        <TableRow className="border-border hover:bg-transparent">
          <TableHead className="text-muted-foreground font-medium">User</TableHead>
          <TableHead className="text-muted-foreground font-medium">Role</TableHead>
          <TableHead className="text-muted-foreground font-medium">Added</TableHead>
          {canManage && (
            <TableHead className="text-muted-foreground font-medium text-right">
              Actions
            </TableHead>
          )}
        </TableRow>
      </TableHeader>
      <TableBody className="divide-y divide-border">
        {members.map((member) => {
          const isPending = pendingId === member.userId;
          return (
            <TableRow
              key={member.userId}
              className="border-border hover:bg-accent/60"
            >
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
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    className="text-muted-foreground hover:text-destructive hover:bg-destructive/10"
                    onClick={() => handleRevoke(member)}
                    disabled={isPending}
                    aria-label={`Remove ${member.displayName || member.username}`}
                  >
                    {isPending ? (
                      <Loader2 className="h-4 w-4 animate-spin" />
                    ) : (
                      <Trash2 className="h-4 w-4" />
                    )}
                  </Button>
                </TableCell>
              )}
            </TableRow>
          );
        })}
      </TableBody>
    </Table>
  );
}
