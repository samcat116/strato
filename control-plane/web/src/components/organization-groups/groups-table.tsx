"use client";

import { LabelBadges, MetadataRowAction, metadataTargets } from "@/components/metadata";
import { PoliciesAction } from "@/components/policies";
import { Badge } from "@/components/ui/badge";
import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { confirmAction } from "@/providers/confirmation-provider";

import { useState } from "react";
import { Pencil, Trash2, Users } from "lucide-react";
import { TableCell, TableRow } from "@/components/ui/table";
import { useDeleteGroup, groupErrorMessage } from "@/lib/hooks";
import { toast } from "sonner";
import type { Group } from "@/types/api";
import { managerLabel } from "./group-manager";

interface GroupsTableProps {
  orgId: string;
  groups: Group[];
  isLoading?: boolean;
  canManage: boolean;
  onEdit: (group: Group) => void;
  onManageMembers: (group: Group) => void;
}

export function GroupsTable({
  orgId,
  groups,
  isLoading,
  canManage,
  onEdit,
  onManageMembers,
}: GroupsTableProps) {
  const deleteGroup = useDeleteGroup(orgId);
  const [pendingId, setPendingId] = useState<string | null>(null);

  const handleDelete = async (group: Group) => {
    if (
      !await confirmAction(
        `Delete the group "${group.name}"? Its members stay, and lose what it gives them.`
      )
    ) {
      return;
    }

    setPendingId(group.id);
    try {
      await deleteGroup.mutateAsync(group.id);
      toast.success(`Deleted ${group.name}`);
    } catch (error) {
      toast.error(groupErrorMessage(error, "Failed to delete group"));
    } finally {
      setPendingId(null);
    }
  };

  return (
    <ResourceTable
      columns={["Name", "Description", "People", "Machines"]}
      isLoading={isLoading}
      isEmpty={groups.length === 0}
      emptyMessage="No groups yet."
    >
      {groups.map((group) => {
        const isPending = pendingId === group.id;
        return (
          <TableRow key={group.id}>
            <TableCell className="font-medium text-foreground">
              {group.name}
              {group.managedBy && (
                <Badge variant="outline" className="ml-2 font-normal text-muted-foreground">
                  {managerLabel(group.managedBy)}
                </Badge>
              )}
              <LabelBadges labels={group.labels} />
            </TableCell>
            <TableCell className="text-muted-foreground text-sm">
              {group.description || "—"}
            </TableCell>
            <TableCell className="text-foreground/80 text-sm">
              {group.memberCount ?? 0}
            </TableCell>
            <TableCell className="text-foreground/80 text-sm">
              {group.machineCount ?? 0}
            </TableCell>
            <TableCell className="text-right">
              <div className="flex items-center justify-end gap-1">
                <MetadataRowAction target={metadataTargets.group(group)} />
                <PoliciesAction type="group" id={group.id} name={group.name} />
                <RowAction
                  icon={Users}
                  label={`Manage members of ${group.name}`}
                  title="Manage"
                  onClick={() => onManageMembers(group)}
                />
                {canManage && (
                  <>
                    <RowAction
                      icon={Pencil}
                      label={`Edit ${group.name}`}
                      title="Edit"
                      onClick={() => onEdit(group)}
                    />
                    <RowAction
                      icon={Trash2}
                      label={`Delete ${group.name}`}
                      title="Delete"
                      onClick={() => handleDelete(group)}
                      destructive
                      busy={isPending}
                    />
                  </>
                )}
              </div>
            </TableCell>
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
