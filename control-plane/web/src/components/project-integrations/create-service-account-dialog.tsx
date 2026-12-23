"use client";

import { useState } from "react";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { useCreateServiceAccount } from "@/lib/hooks/use-project-integrations";

export function CreateServiceAccountDialog({
  projectId,
  onOpenChange,
}: {
  projectId: string;
  onOpenChange: (open: boolean) => void;
}) {
  const [name, setName] = useState("");
  const [description, setDescription] = useState("");
  const create = useCreateServiceAccount(projectId);

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Create Service Account"
      description="An identity for software that calls the Strato API. Give it a role and a SPIFFE ID once it exists."
      submitLabel="Create Service Account"
      pendingLabel="Creating…"
      successMessage={`Service account "${name.trim()}" created`}
      errorFallback="Failed to create service account"
      onSubmit={() =>
        create.mutateAsync({
          name: name.trim(),
          description: description.trim() || undefined,
        })
      }
    >
      <Field id="account-name" label="Name">
        <Input
          id="account-name"
          value={name}
          onChange={(event) => setName(event.target.value)}
          placeholder="deploy-bot"
          required
          autoFocus
        />
      </Field>
      <Field id="account-description" label="Description (optional)">
        <Input
          id="account-description"
          value={description}
          onChange={(event) => setDescription(event.target.value)}
        />
      </Field>
    </FormDialog>
  );
}
