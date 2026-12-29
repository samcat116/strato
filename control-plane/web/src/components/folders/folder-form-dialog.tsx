"use client";

import { useState } from "react";

import { MetadataFields, useMetadataDraft } from "@/components/metadata";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { changedFields } from "@/lib/changed-fields";
import { useCreateFolder, useUpdateFolder } from "@/lib/hooks";
import type { FolderNode } from "@/types/api";
import { FolderLocationSelect } from "./folder-location-select";
import type { FolderRow } from "./folder-tree";

interface FolderFormDialogProps {
  organizationId: string;
  organizationName: string;
  /** Edit this folder; omit to create one. */
  folder?: FolderNode;
  /** Every folder in the organization, to choose a location from. */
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
  const metadata = useMetadataDraft();

  const values = { name: name.trim(), description: description.trim() };
  const changes = changedFields(initial, values);
  const unchanged = folder !== undefined && Object.keys(changes).length === 0;

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={folder ? "Edit Folder" : "Create Folder"}
      info={
        folder
          ? undefined
          : "Group projects, so you can grant access to all of them at once."
      }
      submitLabel={folder ? "Save Changes" : "Create Folder"}
      pendingLabel={folder ? "Saving…" : "Creating…"}
      disabled={!values.name || unchanged}
      onSubmit={async () =>
        folder
          ? update.mutateAsync({ folderId: folder.id, data: changes })
          : create.mutateAsync({ ...values, parentOuId: parentId || null, ...metadata.changes() })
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
        <FolderLocationSelect
          id="folder-parent"
          label="Location"
          organizationId={organizationId}
          organizationName={organizationName}
          rows={parents}
          currentParentId={initialParentId}
          value={parentId}
          onChange={setParentId}
        />
      )}
      {!folder && (
        <MetadataFields
          draft={metadata}
          node={
            parentId
              ? { type: "organizational_unit", id: parentId }
              : { type: "organization", id: organizationId }
          }
          place={{ type: "organization", id: organizationId, folderId: parentId || undefined }}
        />
      )}
    </FormDialog>
  );
}
