"use client";

import { useState } from "react";
import { CheckboxField } from "@/components/ui/checkbox-field";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { changedFields } from "@/lib/changed-fields";
import { useUpdateGuardrail } from "@/lib/hooks/use-governance";
import {
  GuardrailMatchFields,
  guardrailMatchDraft,
  guardrailMatchValues,
  type Guardrail,
} from "./guardrail-match-fields";
import { nodeTypeLabel } from "./iam-nodes";

/**
 * A guardrail keeps the form it was created in: one written as Cedar is edited
 * as Cedar, and the server refuses the other one's fields.
 */
export function EditGuardrailDialog({
  guardrail,
  onOpenChange,
}: {
  guardrail: Guardrail;
  onOpenChange: (open: boolean) => void;
}) {
  const [description, setDescription] = useState(guardrail.description ?? "");
  const [enabled, setEnabled] = useState(guardrail.enabled);
  const [match, setMatch] = useState(() => guardrailMatchDraft(guardrail));
  const [cedarText, setCedarText] = useState(guardrail.cedarText ?? "");
  const update = useUpdateGuardrail();

  const values = {
    description: description.trim(),
    enabled,
    ...(guardrail.authored ? { cedarText } : guardrailMatchValues(match)),
  };
  const [initial] = useState(values);
  const inherited = guardrail.node.type !== "project";

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title={`Edit ${guardrail.name}`}
      description={
        inherited
          ? `Set on the ${nodeTypeLabel(guardrail.node.type).toLowerCase()} above this project, so changes affect every project under it.`
          : undefined
      }
      submitLabel="Save Changes"
      successMessage={`Guardrail "${guardrail.name}" updated`}
      errorFallback="Failed to update guardrail"
      size="lg"
      onSubmit={() =>
        update.mutateAsync({
          id: guardrail.id,
          data: changedFields(initial, values),
        })
      }
    >
      <Field id="guardrail-description" label="Description (optional)">
        <Input
          id="guardrail-description"
          value={description}
          onChange={(event) => setDescription(event.target.value)}
          maxLength={4096}
        />
      </Field>
      {guardrail.authored ? (
        <Field
          id="guardrail-cedar"
          label="Cedar Policy"
          hint="It can only forbid, and only within the place it is set on."
        >
          <Textarea
            id="guardrail-cedar"
            value={cedarText}
            onChange={(event) => setCedarText(event.target.value)}
            className="min-h-48 font-mono"
            spellCheck={false}
            required
          />
        </Field>
      ) : (
        <GuardrailMatchFields value={match} onChange={setMatch} />
      )}
      <CheckboxField
        id="guardrail-enabled"
        label="Enabled"
        hint="While off, it forbids nothing."
        checked={enabled}
        onCheckedChange={setEnabled}
      />
    </FormDialog>
  );
}
