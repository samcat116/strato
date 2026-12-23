"use client";

import { useState } from "react";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { useCreateRegistryCredential } from "@/lib/hooks/use-project-integrations";

/** Mount it only while open, so a secret never outlives the dialog. */
export function CreateRegistryCredentialDialog({
  projectId,
  onOpenChange,
}: {
  projectId: string;
  onOpenChange: (open: boolean) => void;
}) {
  const [registry, setRegistry] = useState("");
  const [username, setUsername] = useState("");
  const [secret, setSecret] = useState("");
  const create = useCreateRegistryCredential(projectId);

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Create Registry Credential"
      description="Lets this project's sandboxes pull images from a private registry."
      submitLabel="Create Credential"
      pendingLabel="Creating…"
      successMessage="Registry credential created"
      errorFallback="Failed to create registry credential"
      onSubmit={() =>
        create.mutateAsync({
          registry: registry.trim(),
          username: username.trim(),
          secret,
        })
      }
    >
      <Field id="registry-host" label="Registry">
        <Input
          id="registry-host"
          value={registry}
          onChange={(event) => setRegistry(event.target.value)}
          placeholder="ghcr.io"
          required
          autoFocus
        />
      </Field>
      <Field id="registry-user" label="Username">
        <Input
          id="registry-user"
          value={username}
          onChange={(event) => setUsername(event.target.value)}
          autoComplete="off"
          required
        />
      </Field>
      <Field
        id="registry-secret"
        label="Secret"
        hint="A password or access token. It can't be shown again."
      >
        <Input
          id="registry-secret"
          type="password"
          value={secret}
          onChange={(event) => setSecret(event.target.value)}
          autoComplete="new-password"
          required
        />
      </Field>
    </FormDialog>
  );
}
