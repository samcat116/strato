"use client";

import { useState } from "react";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import type { ServiceAccount } from "@/lib/api/platform-services";
import { useUpdateServiceAccount } from "@/lib/hooks/use-project-integrations";

export function EditServiceAccountDialog({
  account,
  onOpenChange,
}: {
  account: ServiceAccount;
  onOpenChange: (open: boolean) => void;
}) {
  const [initial] = useState(account.description);
  const [description, setDescription] = useState(initial);
  const update = useUpdateServiceAccount();

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Edit Service Account"
      submitLabel="Save Changes"
      disabled={description.trim() === initial}
      successMessage={`Service account "${account.name}" updated`}
      errorFallback="Failed to update service account"
      onSubmit={() =>
        update.mutateAsync({ id: account.id, description: description.trim() })
      }
    >
      <Field id="edit-account-name" label="Name" hint="A service account's name can't be changed.">
        <Input id="edit-account-name" value={account.name} readOnly className="text-muted-foreground" />
      </Field>
      <Field id="edit-account-description" label="Description (optional)">
        <Input
          id="edit-account-description"
          value={description}
          onChange={(event) => setDescription(event.target.value)}
          maxLength={4096}
          autoFocus
        />
      </Field>
    </FormDialog>
  );
}
