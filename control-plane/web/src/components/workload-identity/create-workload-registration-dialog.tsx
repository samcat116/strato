"use client";

import { useState } from "react";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { useCreateWorkloadRegistration } from "@/lib/hooks/use-workload-registrations";

export function CreateWorkloadRegistrationDialog({
  organizationId,
  organizationName,
  onOpenChange,
}: {
  organizationId: string;
  organizationName: string;
  onOpenChange: (open: boolean) => void;
}) {
  const [spiffeId, setSpiffeId] = useState("");
  const [displayName, setDisplayName] = useState("");
  const create = useCreateWorkloadRegistration();

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Create Registration"
      description={`Registers a workload identity with ${organizationName}. It has no access until it is given a role.`}
      submitLabel="Create Registration"
      pendingLabel="Creating…"
      successMessage="Workload identity registered"
      errorFallback="Failed to register workload identity"
      onSubmit={() =>
        create.mutateAsync({
          spiffeId: spiffeId.trim(),
          organizationId,
          displayName: displayName.trim() || undefined,
        })
      }
    >
      <Field id="registration-spiffe-id" label="SPIFFE ID">
        <Input
          id="registration-spiffe-id"
          value={spiffeId}
          onChange={(event) => setSpiffeId(event.target.value)}
          placeholder="spiffe://example.org/workload/api"
          className="font-mono"
          required
          autoFocus
        />
      </Field>
      <Field id="registration-name" label="Display Name (optional)">
        <Input
          id="registration-name"
          value={displayName}
          onChange={(event) => setDisplayName(event.target.value)}
        />
      </Field>
    </FormDialog>
  );
}
