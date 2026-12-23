"use client";

import { useState } from "react";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { useCreateGuardrail } from "@/lib/hooks/use-governance";

export function CreateGuardrailDialog({
  projectId,
  projectName,
  onOpenChange,
}: {
  projectId: string;
  projectName: string;
  onOpenChange: (open: boolean) => void;
}) {
  const [name, setName] = useState("");
  const [actions, setActions] = useState("");
  const create = useCreateGuardrail();

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Create Guardrail"
      description={`Forbids actions in ${projectName} for everyone, whatever roles they hold.`}
      submitLabel="Create Guardrail"
      pendingLabel="Creating…"
      successMessage={`Guardrail "${name.trim()}" created`}
      errorFallback="Failed to create guardrail"
      onSubmit={() =>
        create.mutateAsync({
          name: name.trim(),
          nodeType: "project",
          nodeId: projectId,
          actions: actions
            .split(",")
            .map((action) => action.trim())
            .filter(Boolean),
          enabled: true,
        })
      }
    >
      <Field id="guardrail-name" label="Name">
        <Input
          id="guardrail-name"
          value={name}
          onChange={(event) => setName(event.target.value)}
          placeholder="no-deletes"
          required
          autoFocus
        />
      </Field>
      <Field
        id="guardrail-actions"
        label="Forbidden Actions"
        hint="Separate actions with commas, or use vm:* for all of a service's. Leave blank to forbid every action."
      >
        <Input
          id="guardrail-actions"
          value={actions}
          onChange={(event) => setActions(event.target.value)}
          placeholder="vm:delete, volume:delete"
          className="font-mono"
        />
      </Field>
    </FormDialog>
  );
}
