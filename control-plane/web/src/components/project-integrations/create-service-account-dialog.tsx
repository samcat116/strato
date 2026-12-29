"use client";

import { useState } from "react";
import { MetadataFields, projectNode, useMetadataDraft } from "@/components/metadata";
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
  const metadata = useMetadataDraft();
  const create = useCreateServiceAccount(projectId);

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Create Service Account"
      info="An identity for software that calls the Strato API. After creating it, give it a role and a SPIFFE ID."
      submitLabel="Create Service Account"
      pendingLabel="Creating…"
      successMessage={`Service account "${name.trim()}" created`}
      errorFallback="Failed to create service account"
      onSubmit={async () =>
        create.mutateAsync({
          name: name.trim(),
          description: description.trim() || undefined,
          ...metadata.changes(),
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
      <MetadataFields draft={metadata} node={projectNode(projectId)} />
    </FormDialog>
  );
}
