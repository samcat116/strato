"use client";

import { useState } from "react";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { useCreateGuardrail } from "@/lib/hooks/use-governance";
import {
  GuardrailMatchFields,
  guardrailMatchDraft,
  guardrailMatchValues,
} from "./guardrail-match-fields";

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
  const [description, setDescription] = useState("");
  const [match, setMatch] = useState(() => guardrailMatchDraft());
  const create = useCreateGuardrail();

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Create Guardrail"
      description={`Forbids actions in ${projectName}, whatever roles people hold.`}
      submitLabel="Create Guardrail"
      pendingLabel="Creating…"
      successMessage={`Guardrail "${name.trim()}" created`}
      errorFallback="Failed to create guardrail"
      size="lg"
      onSubmit={() =>
        create.mutateAsync({
          name: name.trim(),
          description: description.trim() || undefined,
          nodeType: "project",
          nodeId: projectId,
          ...guardrailMatchValues(match),
          enabled: true,
        })
      }
    >
      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="guardrail-name" label="Name">
          <Input
            id="guardrail-name"
            value={name}
            onChange={(event) => setName(event.target.value)}
            placeholder="no-deletes"
            maxLength={128}
            required
            autoFocus
          />
        </Field>
        <Field id="guardrail-description" label="Description (optional)">
          <Input
            id="guardrail-description"
            value={description}
            onChange={(event) => setDescription(event.target.value)}
            maxLength={4096}
          />
        </Field>
      </div>
      <GuardrailMatchFields value={match} onChange={setMatch} />
    </FormDialog>
  );
}
