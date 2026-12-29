"use client";

import { useState } from "react";

import { FormDialog } from "@/components/ui/form-dialog";
import { useMoveFolder } from "@/lib/hooks";
import { FolderLocationSelect } from "./folder-location-select";
import type { FolderRow } from "./folder-tree";
import { moveDestinations } from "./folder-tree";

/** Move a folder, and everything in it, to another place in the organization. */
export function MoveFolderDialog({
  organizationId,
  organizationName,
  row,
  rows,
  onClose,
}: {
  organizationId: string;
  organizationName: string;
  row: FolderRow;
  /** Every folder in the organization. */
  rows: FolderRow[];
  onClose: () => void;
}) {
  const move = useMoveFolder(organizationId);
  const currentParentId = row.ancestors.at(-1)?.id ?? "";
  const [parentId, setParentId] = useState(currentParentId);

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={`Move ${row.folder.name}`}
      description="Everything in the folder moves too. It then inherits access and policies from the new location instead of the current one."
      submitLabel="Move Folder"
      pendingLabel="Moving…"
      disabled={parentId === currentParentId}
      onSubmit={() =>
        move.mutateAsync({
          folderId: row.folder.id,
          parentId: parentId || null,
        })
      }
      successMessage={`Moved "${row.folder.name}"`}
      errorFallback="Failed to move folder"
    >
      <FolderLocationSelect
        id="folder-destination"
        label="New location"
        organizationId={organizationId}
        organizationName={organizationName}
        rows={moveDestinations(rows, row.folder.id)}
        currentParentId={currentParentId}
        value={parentId}
        onChange={setParentId}
      />
    </FormDialog>
  );
}
