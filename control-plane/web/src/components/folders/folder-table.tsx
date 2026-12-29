"use client";

import { useState } from "react";
import Link from "next/link";
import { ArrowRightLeft, Folder, FolderPlus, Pencil, Trash2 } from "lucide-react";
import { toast } from "sonner";

import { LabelBadges, metadataTargets, useLabelSelection } from "@/components/metadata";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { errorMessage } from "@/lib/errors";
import { useDeleteFolder } from "@/lib/hooks";
import { confirmAction } from "@/providers/confirmation-provider";
import type { FolderNode } from "@/types/api";
import { folderContents, type FolderRow } from "./folder-tree";

export interface FolderPermissions {
  canCreate: boolean;
  canUpdate: boolean;
  canMove: boolean;
  canDelete: boolean;
}

export function FolderTable({
  organizationId,
  rows,
  allRows,
  isLoading,
  isSearching,
  permissionsFor,
  onCreateIn,
  onEdit,
  onMove,
}: {
  organizationId: string;
  rows: FolderRow[];
  /** The whole filtered list, when `rows` is one page of it. */
  allRows?: FolderRow[];
  isLoading: boolean;
  /** Search results are not a tree, so they show paths instead of indents. */
  isSearching: boolean;
  permissionsFor: (row: FolderRow) => FolderPermissions;
  onCreateIn: (folder: FolderNode) => void;
  onEdit: (folder: FolderNode) => void;
  onMove: (row: FolderRow) => void;
}) {
  const deleteFolder = useDeleteFolder(organizationId);
  const [busyId, setBusyId] = useState<string | null>(null);

  const remove = async (folder: FolderNode) => {
    if (
      !(await confirmAction(
        `Delete folder "${folder.name}"? Roles granted on it are removed too. It can't be deleted while it holds folders or projects, including any you can't see.`
      ))
    ) {
      return;
    }
    setBusyId(folder.id);
    try {
      await deleteFolder.mutateAsync(folder.id);
      toast.success(`Deleted "${folder.name}"`);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to delete folder"));
    } finally {
      setBusyId(null);
    }
  };

  const hasActions = rows.some((row) =>
    Object.values(permissionsFor(row)).some(Boolean)
  );

  const selection = useLabelSelection(
    rows,
    ({ folder }) => metadataTargets.folder(organizationId)(folder),
    allRows
  );

  return (
    <ResourceTable
      selection={selection.table}
      columns={["Folder", "Contents"]}
      isLoading={isLoading}
      isEmpty={rows.length === 0}
      emptyMessage={
        isSearching
          ? "No folders match your search."
          : "No folders yet. Projects sit at the top level of the organization."
      }
      hasActions={hasActions}
    >
      {rows.map((row) => {
        const { folder, ancestors, path } = row;
        const { canCreate, canUpdate, canMove, canDelete } =
          permissionsFor(row);
        const contents = folderContents(folder);
        return (
          <TableRow key={folder.id}>
            {selection.cell(row)}
            <TableCell>
              <div
                className="flex items-start gap-2"
                style={
                  isSearching
                    ? undefined
                    : { paddingLeft: `${ancestors.length * 1.5}rem` }
                }
              >
                <Folder
                  aria-hidden="true"
                  className="mt-0.5 size-4 shrink-0 text-muted-foreground"
                />
                <div>
                  <Link
                    href={`/folders/${folder.id}`}
                    className="font-medium text-foreground hover:text-info hover:underline"
                  >
                    {isSearching ? path : folder.name}
                  </Link>
                  {folder.description && (
                    <div className="text-sm text-muted-foreground">
                      {folder.description}
                    </div>
                  )}
                  <LabelBadges labels={folder.labels} />
                </div>
              </div>
            </TableCell>
            <TableCell className="text-muted-foreground">
              {contents ?? "Nothing you can see"}
            </TableCell>
            {hasActions && (
              <TableCell className="text-right whitespace-nowrap">
                {canCreate && (
                  <RowAction
                    icon={FolderPlus}
                    label={`Create folder in ${folder.name}`}
                    title="Create folder here"
                    onClick={() => onCreateIn(folder)}
                  />
                )}
                {canUpdate && (
                  <RowAction
                    icon={Pencil}
                    label={`Edit ${folder.name}`}
                    title="Edit"
                    onClick={() => onEdit(folder)}
                  />
                )}
                {canMove && (
                  <RowAction
                    icon={ArrowRightLeft}
                    label={`Move ${folder.name}`}
                    title="Move"
                    onClick={() => onMove(row)}
                  />
                )}
                {canDelete && (
                  <RowAction
                    icon={Trash2}
                    label={`Delete ${folder.name}`}
                    title={
                      contents
                        ? "Move or delete what is in this folder first"
                        : "Delete"
                    }
                    destructive
                    disabled={contents !== null}
                    busy={busyId === folder.id}
                    onClick={() => void remove(folder)}
                  />
                )}
              </TableCell>
            )}
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
