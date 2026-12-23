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
  useRevokeGroupRole,
  roleGrantErrorMessage,
} from "@/lib/hooks";
import type { GrantScope } from "@/lib/api/role-grants";
import { toast } from "sonner";
import type { RoleGrantGroup } from "@/types/api";

interface GroupGrantsTableProps {
  scope: GrantScope;
  grants: RoleGrantGroup[];
  isLoading?: boolean;
  canManage: boolean;
}

export function GroupGrantsTable({
  scope,
  grants,
  isLoading,
  canManage,
}: GroupGrantsTableProps) {
  const revoke = useRevokeGroupRole(scope);
  const [pendingId, setPendingId] = useState<string | null>(null);

  const handleRevoke = async (grant: RoleGrantGroup) => {
    if (!await confirmAction(`Revoke ${grant.name}'s access to this ${scope.type}?`)) {
      return;
    }
    setPendingId(grant.groupId);
    try {
      await revoke.mutateAsync(grant.groupId);
      toast.success(`Revoked ${grant.name}`);
    } catch (error) {
      toast.error(roleGrantErrorMessage(scope, error, "Failed to revoke group"));
    } finally {
      setPendingId(null);
    }
  };

  return (
    <ResourceTable
      columns={["Group", "Role", "Granted"]}
      isLoading={isLoading}
      isEmpty={grants.length === 0}
      emptyMessage={`No groups have been granted a role on this ${scope.type} yet.`}
      hasActions={canManage}
    >
      {grants.map((grant) => {
        const isPending = pendingId === grant.groupId;
        return (
          <TableRow key={grant.groupId}>
            <TableCell className="font-medium text-foreground">
              <span className="flex items-center gap-2">
                {grant.name}
                {grant.external && (
                  <Badge
                    variant="outline"
                    className="border-warning/60 bg-warning/10 text-warning"
                    title="This group belongs to another organization"
                  >
                    External
                  </Badge>
                )}
              </span>
            </TableCell>
            <TableCell>
              <Badge
                variant="secondary"
                className="bg-muted text-foreground"
              >
                {grant.roleDisplayName}
              </Badge>
            </TableCell>
            <TableCell className="text-muted-foreground text-sm">
              {grant.grantedAt
                ? formatDate(grant.grantedAt)
                : "—"}
              {grant.expiresAt && (
                <div className="text-xs text-warning">
                  Expires {formatDate(grant.expiresAt)}
                </div>
              )}
            </TableCell>
            {canManage && (
              <TableCell className="text-right">
                <RowAction
                  icon={Trash2}
                  label={`Revoke ${grant.name}`}
                  title="Revoke"
                  onClick={() => handleRevoke(grant)}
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
