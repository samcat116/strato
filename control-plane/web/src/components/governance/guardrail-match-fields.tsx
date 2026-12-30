"use client";

import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import type { IAMGuardrailListResponse } from "@/lib/api/platform-services";
import { useGroups, usePeople } from "@/lib/hooks";
import { useOrganization, useProjectContext } from "@/providers";

export type Guardrail = IAMGuardrailListResponse["guardrails"][number];
type PrincipalMatch = Guardrail["principalMatch"];
type ResourceMatch = Guardrail["resourceMatch"];

/** What a guardrail forbids, to whom and where, as typed. */
export interface GuardrailMatchDraft {
  /** Separated by commas. Empty for every action. */
  actions: string;
  principalKind: PrincipalMatch["kind"];
  /** The user or group, for those kinds. */
  principalId: string;
  resourceKind: ResourceMatch["kind"];
  environment: string;
}

export function guardrailMatchDraft(guardrail?: Guardrail): GuardrailMatchDraft {
  return {
    actions: guardrail?.actions.join(", ") ?? "",
    principalKind: guardrail?.principalMatch.kind ?? "any",
    principalId: guardrail?.principalMatch.id ?? "",
    resourceKind: guardrail?.resourceMatch.kind ?? "any",
    environment: guardrail?.resourceMatch.value ?? "",
  };
}

/** The draft as request fields. */
export function guardrailMatchValues(draft: GuardrailMatchDraft): {
  actions: string[];
  principalMatch: PrincipalMatch;
  resourceMatch: ResourceMatch;
} {
  const { principalKind, resourceKind } = draft;
  return {
    actions: draft.actions
      .split(",")
      .map((action) => action.trim())
      .filter(Boolean),
    principalMatch:
      principalKind === "user" || principalKind === "group"
        ? { kind: principalKind, id: draft.principalId }
        : { kind: principalKind },
    resourceMatch:
      resourceKind === "environment"
        ? { kind: resourceKind, value: draft.environment.trim() }
        : { kind: resourceKind },
  };
}

/** The structured half of a guardrail, for those not written as Cedar. */
export function GuardrailMatchFields({
  value,
  onChange,
}: {
  value: GuardrailMatchDraft;
  onChange: (value: GuardrailMatchDraft) => void;
}) {
  const { currentProject } = useProjectContext();
  const set = (changes: Partial<GuardrailMatchDraft>) =>
    onChange({ ...value, ...changes });
  // The server refuses a limit that would keep everyone, administrators
  // included, from ever changing it again. Blank would be one.
  const isUnconditional =
    value.principalKind === "any" && value.resourceKind === "any";

  return (
    <>
      <Field
        id="guardrail-actions"
        label="Forbidden Actions"
        info="Separate actions with commas, or use vm:* for all of a service's."
        hint={
          isUnconditional
            ? "A limit on everyone and everything can't include iam:setPolicy, which is needed to undo it."
            : "Leave blank to forbid every action."
        }
      >
        <Input
          id="guardrail-actions"
          value={value.actions}
          onChange={(event) => set({ actions: event.target.value })}
          placeholder="vm:delete, volume:delete"
          className="font-mono"
          required={isUnconditional}
        />
      </Field>
      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="guardrail-principal" label="Applies To">
          <NativeSelect
            id="guardrail-principal"
            value={value.principalKind}
            onChange={(event) =>
              set({
                principalKind: event.target.value as PrincipalMatch["kind"],
                principalId: "",
              })
            }
          >
            <option value="any">Everyone</option>
            <option value="user">One user</option>
            <option value="group">One group</option>
            <option value="external_to_organization">
              People outside the organization
            </option>
          </NativeSelect>
        </Field>
        {(value.principalKind === "user" || value.principalKind === "group") && (
          <PrincipalField
            kind={value.principalKind}
            value={value.principalId}
            onChange={(principalId) => set({ principalId })}
          />
        )}
      </div>
      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="guardrail-resource" label="On">
          <NativeSelect
            id="guardrail-resource"
            value={value.resourceKind}
            onChange={(event) =>
              set({ resourceKind: event.target.value as ResourceMatch["kind"] })
            }
          >
            <option value="any">All resources</option>
            <option value="environment">One environment</option>
          </NativeSelect>
        </Field>
        {value.resourceKind === "environment" && (
          <Field id="guardrail-environment" label="Environment">
            <Input
              id="guardrail-environment"
              value={value.environment}
              onChange={(event) => set({ environment: event.target.value })}
              list="guardrail-environments"
              autoComplete="off"
              required
            />
            {/* Suggestions only: a guardrail set on a folder or organization
                can name an environment this project doesn't have. */}
            <datalist id="guardrail-environments">
              {currentProject?.environments.map((name) => (
                <option key={name} value={name} />
              ))}
            </datalist>
          </Field>
        )}
      </div>
    </>
  );
}

function PrincipalField({
  kind,
  value,
  onChange,
}: {
  kind: "user" | "group";
  value: string;
  onChange: (value: string) => void;
}) {
  const { currentOrg } = useOrganization();
  const users = usePeople(currentOrg?.id, kind === "user");
  const groups = useGroups(kind === "group" ? (currentOrg?.id ?? "") : "");
  const { data, isError } = kind === "user" ? users : groups;
  const options = (kind === "user"
    ? users.data?.map(({ id, displayName, username }) => ({
        id,
        name: displayName ? `${displayName} (${username})` : username,
      }))
    : groups.data?.map(({ id, name }) => ({ id, name }))) ?? [];
  const isListed = options.some(({ id }) => id === value);

  return (
    <Field
      id="guardrail-principal-id"
      label={kind === "user" ? "User" : "Group"}
      hint={isError ? `The ${kind}s could not be loaded.` : undefined}
    >
      <NativeSelect
        id="guardrail-principal-id"
        value={value}
        onChange={(event) => onChange(event.target.value)}
        required
      >
        <option value="">{data || isError ? `Choose a ${kind}` : "Loading…"}</option>
        {options.map(({ id, name }) => (
          <option key={id} value={id}>
            {name}
          </option>
        ))}
        {value && !isListed && (
          <option value={value}>
            {data ? `Unknown ${kind} (${value})` : value}
          </option>
        )}
      </NativeSelect>
    </Field>
  );
}
