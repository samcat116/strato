"use client";

import { useState } from "react";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import type { RegistryPullSecret } from "@/lib/api/platform-services";
import { useRotateRegistryCredential } from "@/lib/hooks/use-project-integrations";

/** Mount it only while open, so a secret never outlives the dialog. */
export function RotateRegistryCredentialDialog({
  projectId,
  credential,
  onOpenChange,
}: {
  projectId: string;
  credential: RegistryPullSecret & { id: string };
  onOpenChange: (open: boolean) => void;
}) {
  const [initialUsername] = useState(credential.username);
  const [username, setUsername] = useState(initialUsername);
  const [secret, setSecret] = useState("");
  const rotate = useRotateRegistryCredential(projectId);

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Rotate Registry Credential"
      description={`Replaces the secret for ${credential.registry}.`}
      info="Later image pulls use the new one."
      submitLabel="Rotate Credential"
      pendingLabel="Rotating…"
      successMessage={`Credential for ${credential.registry} rotated`}
      errorFallback="Failed to rotate registry credential"
      onSubmit={() =>
        rotate.mutateAsync({
          id: credential.id,
          data: {
            secret,
            // Left out, the username stays as it is.
            username:
              username.trim() === initialUsername ? undefined : username.trim(),
          },
        })
      }
    >
      <Field
        id="rotate-secret"
        label="New secret"
        info="A password or access token. It can't be shown again."
      >
        <Input
          id="rotate-secret"
          type="password"
          value={secret}
          onChange={(event) => setSecret(event.target.value)}
          autoComplete="new-password"
          required
          autoFocus
        />
      </Field>
      <Field id="rotate-username" label="Username">
        <Input
          id="rotate-username"
          value={username}
          onChange={(event) => setUsername(event.target.value)}
          autoComplete="off"
          required
        />
      </Field>
    </FormDialog>
  );
}
