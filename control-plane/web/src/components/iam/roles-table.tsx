"use client";

import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { confirmAction } from "@/providers/confirmation-provider";

import { useState } from "react";
import { Eye, Lock, Pencil, Trash2 } from "lucide-react";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { useDeleteRole, iamErrorMessage } from "@/lib/hooks";
import { toast } from "sonner";
import type { IAMRole, IAMRoleOwnerType } from "@/types/api";

interface RolesTableProps {
  ownerType: IAMRoleOwnerType;
  ownerId: string;
  roles: IAMRole[];
  isLoading?: boolean;
  canManage: boolean;
  onEdit: (role: IAMRole) => void;
}

export function RolesTable({
  ownerType,
  ownerId,
  roles,
  isLoading,
  canManage,
  onEdit,
}: RolesTableProps) {
  const deleteRole = useDeleteRole(ownerType, ownerId);
  const [pendingId, setPendingId] = useState<string | null>(null);

  const handleDelete = async (role: IAMRole) => {
    if (
      !await confirmAction(
        `Delete the role "${role.name}"? This can't be undone. If any principal is still bound to it, the delete will be refused until those bindings are revoked.`
      )
    ) {
      return;
    }

    setPendingId(role.id);
    try {
      await deleteRole.mutateAsync(role.id);
      toast.success(`Deleted ${role.name}`);
    } catch (error) {
      // The backend answers 409 with the count of active bindings; surface it.
      toast.error(iamErrorMessage(error, "Failed to delete role"));
    } finally {
      setPendingId(null);
    }
  };

  return (
    <ResourceTable
      columns={["Name", "Description", "Actions granted"]}
      isLoading={isLoading}
      isEmpty={roles.length === 0}
      emptyMessage="No custom roles defined yet. The seeded viewer, operator, editor, and admin roles are always available to bind."
    >
      {roles.map((role) => {
        const isPending = pendingId === role.id;
        return (
          <TableRow key={role.id}>
            <TableCell className="font-medium text-foreground">
              <span className="flex items-center gap-2">
                {role.name}
                {role.managed && (
                  <Badge
                    variant="secondary"
                    className="bg-muted text-muted-foreground gap-1"
                    title="A seeded default role, immutable through the API"
                  >
                    <Lock className="h-3 w-3" />
                    Managed
                  </Badge>
                )}
              </span>
            </TableCell>
            <TableCell className="text-muted-foreground text-sm max-w-xs truncate">
              {role.description || "—"}
            </TableCell>
            <TableCell className="text-foreground/80 text-sm">
              {role.actions.length}
            </TableCell>
            <TableCell className="text-right">
              <div className="flex items-center justify-end gap-1">
                {role.managed ? (
                  <RowAction
                    icon={Eye}
                    label={`View ${role.name}`}
                    title="View role"
                    onClick={() => onEdit(role)}
                  />
                ) : (
                  canManage && (
                    <>
                      <RowAction
                        icon={Pencil}
                        label={`Edit ${role.name}`}
                        title="Edit"
                        onClick={() => onEdit(role)}
                      />
                      <RowAction
                        icon={Trash2}
                        label={`Delete ${role.name}`}
                        title="Delete"
                        onClick={() => handleDelete(role)}
                        destructive
                        busy={isPending}
                      />
                    </>
                  )
                )}
              </div>
            </TableCell>
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
