"use client";

import { AccessAction } from "@/components/policies";
import { RowAction } from "@/components/ui/row-action";
import {
  LabelBadges,
  MetadataRowAction,
  metadataTargets,
  useLabelSelection,
} from "@/components/metadata";
import { ResourceTable } from "@/components/ui/resource-table";
import { errorMessage } from "@/lib/errors";

import { confirmAction } from "@/providers/confirmation-provider";

import { useState } from "react";
import { ListChecks, Pencil, Trash2 } from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { TableCell, TableRow } from "@/components/ui/table";
import { securityGroupsApi } from "@/lib/api/security-groups";
import { toast } from "sonner";
import { usePermissions } from "@/lib/hooks/use-permissions";
import type { ActionCheckItem, SecurityGroup } from "@/types/api";

interface SecurityGroupTableProps {
  groups: SecurityGroup[];
  /** The whole filtered list, when `groups` is one page of it. */
  allItems?: SecurityGroup[];
  isLoading?: boolean;
  onRefresh?: () => void;
  onEdit?: (group: SecurityGroup) => void;
  onManageRules?: (group: SecurityGroup) => void;
}

export function SecurityGroupTable({
  groups,
  allItems,
  isLoading,
  onRefresh,
  onEdit,
  onManageRules,
}: SecurityGroupTableProps) {
  const [busyId, setBusyId] = useState<string | null>(null);
  const { permissions } = usePermissions(groups.flatMap((group): ActionCheckItem[] => [
    { key: `update:${group.id}`, action: "securitygroup:update", node: { type: "security_group", id: group.id } },
    { key: `delete:${group.id}`, action: "securitygroup:delete", node: { type: "security_group", id: group.id } },
  ]));

  const handleDelete = async (group: SecurityGroup) => {
    if (
      !await confirmAction(`Delete security group "${group.name}"? This can't be undone.`)
    ) {
      return;
    }
    setBusyId(group.id);
    try {
      await securityGroupsApi.delete(group.id);
      toast.success(`Deleted security group "${group.name}"`);
      onRefresh?.();
    } catch (error) {
      toast.error(
        errorMessage(error, "Failed to delete security group")
      );
    } finally {
      setBusyId(null);
    }
  };

  const selection = useLabelSelection(groups, metadataTargets.securityGroup, allItems);

  return (
    <ResourceTable
      selection={selection.table}
      columns={["Name", "Description", "Rules", "Attachments"]}
      isLoading={isLoading}
      isEmpty={groups.length === 0}
      emptyMessage="No security groups found. Create one to get started."
    >
      {groups.map((group) => {
        const inUse = group.attachmentCount > 0;
        const deletable = !group.isDefault && !inUse;
        const disabledReason = group.isDefault
          ? "The default security group cannot be deleted"
          : inUse
            ? "Detach all interfaces before deleting"
            : undefined;
        return (
          <TableRow key={group.id}>
            {selection.cell(group)}
            <TableCell>
              <span className="font-medium text-foreground">{group.name}</span>
              {group.isDefault && (
                <Badge
                  variant="outline"
                  className="ml-2 border-input text-muted-foreground"
                >
                  default
                </Badge>
              )}
              <LabelBadges labels={group.labels} />
            </TableCell>
            <TableCell className="text-foreground/80">
              {group.description || "—"}
            </TableCell>
            <TableCell className="text-foreground/80">
              {group.rules.length}
            </TableCell>
            <TableCell className="text-foreground/80">
              {group.attachmentCount}
            </TableCell>
            <TableCell className="text-right">
              <MetadataRowAction target={metadataTargets.securityGroup(group)} />
              <AccessAction type="security_group" id={group.id} name={group.name} />
              {permissions[`update:${group.id}`] && (
                <RowAction
                  icon={ListChecks}
                  label={`Manage rules for ${group.name}`}
                  title="Manage rules"
                  onClick={() => onManageRules?.(group)}
                  disabled={busyId === group.id}
                />
              )}
              {permissions[`update:${group.id}`] && (
                <RowAction
                  icon={Pencil}
                  label={`Edit ${group.name}`}
                  title="Edit name and description"
                  onClick={() => onEdit?.(group)}
                  disabled={busyId === group.id}
                />
              )}
              {permissions[`delete:${group.id}`] && (
                <RowAction
                  icon={Trash2}
                  label={`Delete ${group.name}`}
                  title={disabledReason ?? "Delete security group"}
                  onClick={() => handleDelete(group)}
                  destructive
                  disabled={!deletable}
                  busy={busyId === group.id}
                />
              )}
            </TableCell>
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
