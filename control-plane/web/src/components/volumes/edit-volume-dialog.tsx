"use client";

import { useState } from "react";

import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { volumesApi } from "@/lib/api/volumes";
import type { Volume } from "@/types/api";

/** Renames or describes a volume. Mount it to open it. */
export function EditVolumeDialog({
  volume,
  onClose,
  onSaved,
}: {
  volume: Volume;
  onClose: () => void;
  onSaved: () => void;
}) {
  const [name, setName] = useState(volume.name);
  const [description, setDescription] = useState(volume.description);

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="Edit Volume"
      submitLabel="Save Changes"
      disabled={!name.trim()}
      onSubmit={async () => {
        await volumesApi.update(volume.id!, {
          name: name.trim(),
          description: description.trim(),
        });
        onSaved();
      }}
      successMessage="Volume updated"
      errorFallback="Failed to update volume"
    >
      <Field id="edit-volume-name" label="Name">
        <Input
          id="edit-volume-name"
          value={name}
          onChange={(event) => setName(event.target.value)}
          required
          autoFocus
        />
      </Field>
      <Field id="edit-volume-description" label="Description (optional)">
        <Input
          id="edit-volume-description"
          value={description}
          onChange={(event) => setDescription(event.target.value)}
        />
      </Field>
    </FormDialog>
  );
}
