"use client";

import { useState } from "react";

import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { NativeSelect } from "@/components/ui/native-select";
import { useMoveFolder } from "@/lib/hooks";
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
      description="Everything in the folder moves with it. Access and policies inherited from the current location stop applying, and those of the new location start."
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
      <Field id="folder-destination" label="New location">
        <NativeSelect
          id="folder-destination"
          value={parentId}
          onChange={(event) => setParentId(event.target.value)}
        >
          <option value="">{organizationName} (top level)</option>
          {moveDestinations(rows, row.folder.id).map((destination) => (
            <option key={destination.folder.id} value={destination.folder.id}>
              {destination.path}
            </option>
          ))}
        </NativeSelect>
      </Field>
    </FormDialog>
  );
}
