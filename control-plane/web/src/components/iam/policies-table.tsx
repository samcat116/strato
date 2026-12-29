"use client";

import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { confirmAction } from "@/providers/confirmation-provider";

import { useState } from "react";
import { Pencil, Trash2 } from "lucide-react";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import {
  useDeletePolicy,
  useUpdatePolicy,
  iamErrorMessage,
} from "@/lib/hooks";
import { toast } from "sonner";
import type { IAMPolicy, IAMRoleOwnerType } from "@/types/api";

interface PoliciesTableProps {
  ownerType: IAMRoleOwnerType;
  ownerId: string;
  policies: IAMPolicy[];
  isLoading?: boolean;
  canManage: boolean;
  onEdit: (policy: IAMPolicy) => void;
}

export function PoliciesTable({
  ownerType,
  ownerId,
  policies,
  isLoading,
  canManage,
  onEdit,
}: PoliciesTableProps) {
  const deletePolicy = useDeletePolicy(ownerType, ownerId);
  const updatePolicy = useUpdatePolicy(ownerType, ownerId);
  const [pendingId, setPendingId] = useState<string | null>(null);

  const handleDelete = async (policy: IAMPolicy) => {
    if (
      !await confirmAction(
        `Delete the policy "${policy.name}"? This can't be undone.`
      )
    ) {
      return;
    }
    setPendingId(policy.id);
    try {
      await deletePolicy.mutateAsync(policy.id);
      toast.success(`Deleted ${policy.name}`);
    } catch (error) {
      toast.error(iamErrorMessage(error, "Failed to delete policy"));
    } finally {
      setPendingId(null);
    }
  };

  const handleToggleEnabled = async (policy: IAMPolicy, enabled: boolean) => {
    setPendingId(policy.id);
    try {
      await updatePolicy.mutateAsync({
        policyId: policy.id,
        data: { enabled },
      });
      toast.success(
        `${enabled ? "Enabled" : "Disabled"} ${policy.name}`
      );
    } catch (error) {
      toast.error(iamErrorMessage(error, "Failed to update policy"));
    } finally {
      setPendingId(null);
    }
  };

  return (
    <ResourceTable
      columns={["Name", "Effect", "Enabled"]}
      isLoading={isLoading}
      isEmpty={policies.length === 0}
      emptyMessage="None. Policies have replaced them."
      hasActions={canManage}
    >
      {policies.map((policy) => {
        const isPending = pendingId === policy.id;
        return (
          <TableRow key={policy.id}>
            <TableCell className="font-medium text-foreground">
              <div className="flex flex-col">
                <span>{policy.name}</span>
                {policy.description && (
                  <span className="text-xs text-muted-foreground">
                    {policy.description}
                  </span>
                )}
              </div>
            </TableCell>
            <TableCell>
              {policy.effect === "forbid" ? (
                <Badge
                  variant="outline"
                  className="border-destructive/60 bg-destructive/10 text-destructive"
                >
                  Forbid
                </Badge>
              ) : (
                <Badge
                  variant="outline"
                  className="border-success/60 bg-success/10 text-success"
                >
                  Permit
                </Badge>
              )}
            </TableCell>
            <TableCell>
              <label className="flex items-center gap-2 text-sm text-foreground">
                <input
                  type="checkbox"
                  checked={policy.enabled}
                  onChange={(e) =>
                    handleToggleEnabled(policy, e.target.checked)
                  }
                  disabled={!canManage || isPending}
                  className="size-4 shrink-0 accent-primary disabled:opacity-50"
                />
                {policy.enabled ? "On" : "Off"}
              </label>
            </TableCell>
            {canManage && (
              <TableCell className="text-right">
                <div className="flex items-center justify-end gap-1">
                  <RowAction
                    icon={Pencil}
                    label={`Edit ${policy.name}`}
                    title="Edit"
                    onClick={() => onEdit(policy)}
                  />
                  <RowAction
                    icon={Trash2}
                    label={`Delete ${policy.name}`}
                    title="Delete"
                    onClick={() => handleDelete(policy)}
                    destructive
                    busy={isPending}
                  />
                </div>
              </TableCell>
            )}
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
