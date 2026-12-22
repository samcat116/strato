"use client";

import { useState } from "react";

import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { sandboxesApi } from "@/lib/api/sandboxes";
import { changedFields } from "@/lib/changed-fields";
import type { Sandbox } from "@/types/api";

/** Renames a sandbox or changes its idle budget. */
export function EditSandboxDialog({
  sandbox,
  onClose,
  onSaved,
}: {
  sandbox: Sandbox;
  onClose: () => void;
  onSaved: () => void;
}) {
  const [initial] = useState({
    name: sandbox.name,
    ttlSeconds: sandbox.ttlSeconds ?? undefined,
  });
  const [name, setName] = useState(initial.name);
  const [ttl, setTTL] = useState(String(initial.ttlSeconds ?? ""));

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="Edit Sandbox"
      description="Saving counts as activity, so the idle countdown starts over."
      submitLabel="Save Changes"
      disabled={!name.trim()}
      onSubmit={async () => {
        await sandboxesApi.update(
          sandbox.id,
          changedFields(initial, {
            name: name.trim(),
            ttlSeconds: ttl ? Number(ttl) : undefined,
          })
        );
        onSaved();
      }}
      successMessage="Sandbox updated"
      errorFallback="Failed to update sandbox"
    >
      <Field id="edit-sandbox-name" label="Name">
        <Input
          id="edit-sandbox-name"
          value={name}
          onChange={(event) => setName(event.target.value)}
          required
          autoFocus
        />
      </Field>
      <Field
        id="edit-sandbox-ttl"
        label={initial.ttlSeconds ? "Idle TTL (seconds)" : "Idle TTL (seconds, optional)"}
        hint={
          initial.ttlSeconds
            ? "The sandbox is deleted after being idle this long."
            : "The sandbox is deleted after being idle this long. Once set, it can be changed but not removed."
        }
      >
        <Input
          id="edit-sandbox-ttl"
          type="number"
          min={1}
          value={ttl}
          onChange={(event) => setTTL(event.target.value)}
          required={!!initial.ttlSeconds}
        />
      </Field>
    </FormDialog>
  );
}
