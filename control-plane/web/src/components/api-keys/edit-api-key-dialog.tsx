"use client";

import { useState } from "react";

import {
  CredentialRestrictionFields,
  restrictionDraft,
  restrictionFromDraft,
} from "@/components/credentials/credential-restriction-fields";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { changedFields } from "@/lib/changed-fields";
import { useUpdateAPIKey } from "@/lib/hooks";
import type { APIKey } from "@/types/api";

/** Renames a key or changes what it may do. The key itself stays the same. */
export function EditAPIKeyDialog({
  apiKey,
  onOpenChange,
}: {
  apiKey: APIKey;
  onOpenChange: (open: boolean) => void;
}) {
  const [initial] = useState({
    name: apiKey.name,
    restriction: restrictionDraft(apiKey.restriction),
  });
  const [name, setName] = useState(initial.name);
  const [restriction, setRestriction] = useState(initial.restriction);
  const updateKey = useUpdateAPIKey();

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Edit API Key"
      description="Clients keep using the same key. A change to its access applies to their next request."
      submitLabel="Save Changes"
      successMessage={`API key "${name.trim()}" updated`}
      errorFallback="Failed to update API key"
      size="lg"
      onSubmit={async () => {
        if (!name.trim()) throw new Error("Please enter a name for the API key");
        await updateKey.mutateAsync({
          id: apiKey.id,
          data: changedFields(
            {
              name: initial.name,
              restriction: restrictionFromDraft(initial.restriction),
            },
            { name: name.trim(), restriction: restrictionFromDraft(restriction) }
          ),
        });
      }}
    >
      <Field id="keyName" label="Name">
        <Input
          id="keyName"
          value={name}
          onChange={(event) => setName(event.target.value)}
          maxLength={128}
        />
      </Field>
      <CredentialRestrictionFields
        value={restriction}
        onChange={setRestriction}
      />
    </FormDialog>
  );
}
