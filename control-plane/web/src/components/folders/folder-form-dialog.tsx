"use client";

import { useState } from "react";

import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { changedFields } from "@/lib/changed-fields";
import { useCreateFolder, useUpdateFolder } from "@/lib/hooks";
import type { FolderNode } from "@/types/api";
import type { FolderRow } from "./folder-tree";

interface FolderFormDialogProps {
  organizationId: string;
  organizationName: string;
  /** Edit this folder; omit to create one. */
  folder?: FolderNode;
  /** Folders a new one can go in. */
  parents?: FolderRow[];
  /** The parent selected at first; empty for the top level. */
  initialParentId?: string;
  onClose: () => void;
}

/** Create a folder, or change an existing one's name and description. */
export function FolderFormDialog({
  organizationId,
  organizationName,
  folder,
  parents = [],
  initialParentId = "",
  onClose,
}: FolderFormDialogProps) {
  const create = useCreateFolder(organizationId);
  const update = useUpdateFolder(organizationId);
  const [initial] = useState({
    name: folder?.name ?? "",
    description: folder?.description ?? "",
  });
  const [name, setName] = useState(initial.name);
  const [description, setDescription] = useState(initial.description);
  const [parentId, setParentId] = useState(initialParentId);

  const values = { name: name.trim(), description: description.trim() };
  const changes = changedFields(initial, values);
  const unchanged = folder !== undefined && Object.keys(changes).length === 0;

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={folder ? "Edit Folder" : "Create Folder"}
      description={
        folder
          ? undefined
          : "Group projects, so you can grant access to all of them at once."
      }
      submitLabel={folder ? "Save Changes" : "Create Folder"}
      pendingLabel={folder ? "Saving…" : "Creating…"}
      disabled={!values.name || unchanged}
      onSubmit={() =>
        folder
          ? update.mutateAsync({ folderId: folder.id, data: changes })
          : create.mutateAsync({ ...values, parentOuId: parentId || null })
      }
      successMessage={
        folder ? `Updated "${values.name}"` : `Created "${values.name}"`
      }
      errorFallback={
        folder ? "Failed to update folder" : "Failed to create folder"
      }
    >
      <Field id="folder-name" label="Name">
        <Input
          id="folder-name"
          value={name}
          onChange={(event) => setName(event.target.value)}
          required
          autoFocus
        />
      </Field>
      <Field id="folder-description" label="Description (optional)">
        <Input
          id="folder-description"
          value={description}
          onChange={(event) => setDescription(event.target.value)}
        />
      </Field>
      {!folder && (
        <Field id="folder-parent" label="Location">
          <NativeSelect
            id="folder-parent"
            value={parentId}
            onChange={(event) => setParentId(event.target.value)}
          >
            <option value="">{organizationName} (top level)</option>
            {parents.map((row) => (
              <option key={row.folder.id} value={row.folder.id}>
                {row.path}
              </option>
            ))}
          </NativeSelect>
        </Field>
      )}
    </FormDialog>
  );
}
