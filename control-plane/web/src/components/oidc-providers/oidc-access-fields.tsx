"use client";

import { Plus, TriangleAlert, X } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Field } from "@/components/ui/field";
import { InfoTip } from "@/components/ui/info-tip";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { Textarea } from "@/components/ui/textarea";
import { permissionLabel, SHORTCUTS } from "@/components/policies/policy-model";
import { useGroups } from "@/lib/hooks/use-groups";
import type { IAMRole, OIDCProvider } from "@/types/api";

interface ClaimMapping {
  claimValue: string;
  /** The role or group the value maps to. */
  targetID: string;
}

/** The built-in roles, in the form of a list that was loaded. */
const ROLES = {
  data: SHORTCUTS.map((role) => ({ id: role, name: permissionLabel(role) })),
  isError: false,
};

/** What people get when they sign in, as typed. */
export interface OIDCAccessDraft {
  groupsClaim: string;
  /** Empty for membership alone. */
  defaultRole: string;
  /** One value per line: a value may contain commas or spaces. */
  adminClaimValues: string;
  roleMappings: ClaimMapping[];
  groupMappings: ClaimMapping[];
}

export function oidcAccessDraft(
  provider: OIDCProvider | null | undefined
): OIDCAccessDraft {
  return {
    groupsClaim: provider?.groupsClaim ?? "",
    defaultRole: provider?.defaultRole ?? "",
    adminClaimValues: (provider?.adminClaimValues ?? []).join("\n"),
    roleMappings: (provider?.roleMappings ?? []).map(
      ({ claimValue, role }) => ({ claimValue, targetID: role })
    ),
    groupMappings: (provider?.groupMappings ?? []).map(
      ({ claimValue, groupID }) => ({ claimValue, targetID: groupID })
    ),
  };
}

/** Whether signing in with the provider gives anyone a role or a group. */
export function oidcGivesAccess(provider: OIDCProvider): boolean {
  return Boolean(
    provider.defaultRole ||
      provider.adminClaimValues?.length ||
      provider.roleMappings?.length ||
      provider.groupMappings?.length
  );
}

// Claim values are sent exactly as typed. The server compares them with the
// token's as they are, so one with a space at its end must keep it.

const isBlank = (text: string) => text.trim() === "";

/** The rows with anything in them, so an added row can be left blank. */
function filledRows(mappings: ClaimMapping[]): ClaimMapping[] {
  return mappings.filter((row) => !isBlank(row.claimValue) || row.targetID);
}

/** The draft as request fields. */
export function oidcAccessValues(draft: OIDCAccessDraft) {
  return {
    groupsClaim: draft.groupsClaim.trim(),
    // Null, unlike leaving it out, takes an existing default role away.
    defaultRole: (draft.defaultRole || null) as IAMRole | null,
    adminClaimValues: draft.adminClaimValues
      .split("\n")
      .filter((value) => !isBlank(value)),
    roleMappings: filledRows(draft.roleMappings).map(
      ({ claimValue, targetID }) => ({ claimValue, role: targetID as IAMRole })
    ),
    groupMappings: filledRows(draft.groupMappings).map(
      ({ claimValue, targetID }) => ({ claimValue, groupID: targetID })
    ),
  };
}

/** What is wrong with the draft, if anything. */
export function oidcAccessProblem(draft: OIDCAccessDraft): string | undefined {
  const isIncomplete = (row: ClaimMapping) =>
    isBlank(row.claimValue) || !row.targetID;
  if (filledRows(draft.roleMappings).some(isIncomplete)) {
    return "Each role mapping needs a claim value and a role";
  }
  if (filledRows(draft.groupMappings).some(isIncomplete)) {
    return "Each group mapping needs a claim value and a group";
  }
}

/** Who gets which role and groups when they sign in through a provider. */
export function OIDCAccessFields({
  orgId,
  value,
  onChange,
}: {
  orgId: string;
  value: OIDCAccessDraft;
  onChange: (value: OIDCAccessDraft) => void;
}) {
  const groups = useGroups(orgId);
  const set = (changes: Partial<OIDCAccessDraft>) =>
    onChange({ ...value, ...changes });

  const usesClaim =
    value.adminClaimValues.trim() !== "" ||
    value.roleMappings.length > 0 ||
    value.groupMappings.length > 0;

  return (
    <>
      <div className="grid gap-4 sm:grid-cols-3">
        <Field
          id="oidcGroupsClaim"
          label="Groups Claim"
          info="The ID token claim that lists a person's groups or roles."
        >
          <Input
            id="oidcGroupsClaim"
            placeholder="groups"
            value={value.groupsClaim}
            onChange={(event) => set({ groupsClaim: event.target.value })}
            className="font-mono"
          />
        </Field>
        <Field
          id="oidcAdminClaimValues"
          label="Administrator Claim Values"
          hint="One per line. Anyone with one of these becomes an organization admin."
        >
          <Textarea
            id="oidcAdminClaimValues"
            value={value.adminClaimValues}
            onChange={(event) => set({ adminClaimValues: event.target.value })}
            className="font-mono"
          />
        </Field>
        <Field
          id="oidcDefaultRole"
          label="Default Role"
          info="For people whose claim matches nothing here."
        >
          <NativeSelect
            id="oidcDefaultRole"
            value={value.defaultRole}
            onChange={(event) => set({ defaultRole: event.target.value })}
          >
            <option value="">None (membership only)</option>
            <TargetOptions
              kind="role"
              query={ROLES}
              selected={value.defaultRole}
            />
          </NativeSelect>
        </Field>
      </div>

      {usesClaim && !value.groupsClaim.trim() && (
        <p className="flex items-center gap-2 text-sm text-warning">
          <TriangleAlert className="size-4 shrink-0" />
          The values below and the administrator values do nothing until you
          name the groups claim.
        </p>
      )}

      <div className="grid gap-6 border-t border-border pt-4 sm:grid-cols-2">
        <MappingRows
          kind="role"
          info="Sets the organization role at each sign-in. Administrator values come first, then the first match here."
          query={ROLES}
          mappings={value.roleMappings}
          onChange={(roleMappings) => set({ roleMappings })}
        />
        <MappingRows
          kind="group"
          info="Every match applies."
          hint="At each sign-in, people are added to and removed from the groups named here."
          query={groups}
          mappings={value.groupMappings}
          onChange={(groupMappings) => set({ groupMappings })}
        />
      </div>
    </>
  );
}

type MappingKind = "role" | "group";

interface TargetQuery {
  data?: { id?: string; name: string }[];
  isError: boolean;
}

function MappingRows({
  kind,
  info,
  hint,
  query,
  mappings,
  onChange,
}: {
  kind: MappingKind;
  info: string;
  hint?: string;
  query: TargetQuery;
  mappings: ClaimMapping[];
  onChange: (mappings: ClaimMapping[]) => void;
}) {
  const title = kind === "role" ? "Role" : "Group";
  const setRow = (index: number, changes: Partial<ClaimMapping>) =>
    onChange(
      mappings.map((row, i) => (i === index ? { ...row, ...changes } : row))
    );

  return (
    <fieldset className="min-w-0 space-y-2">
      <legend className="mb-2 flex items-center gap-1.5 text-sm font-medium">
        {title} Mappings
        <InfoTip label={`${title} Mappings`}>{info}</InfoTip>
      </legend>
      {hint && <p className="text-xs text-muted-foreground">{hint}</p>}
      {query.isError && (
        <p className="text-xs text-destructive">
          The {kind}s could not be loaded.
        </p>
      )}
      {mappings.map((mapping, index) => (
        <div key={index} className="flex items-center gap-2">
          <Input
            aria-label={`${title} mapping ${index + 1} claim value`}
            placeholder="Claim value"
            value={mapping.claimValue}
            onChange={(event) =>
              setRow(index, { claimValue: event.target.value })
            }
            className="font-mono"
          />
          <NativeSelect
            aria-label={`${title} mapping ${index + 1} ${kind}`}
            value={mapping.targetID}
            onChange={(event) =>
              setRow(index, { targetID: event.target.value })
            }
          >
            <option value="">Choose a {kind}</option>
            <TargetOptions
              kind={kind}
              query={query}
              selected={mapping.targetID}
            />
          </NativeSelect>
          <Button
            type="button"
            variant="ghost"
            size="icon"
            aria-label={`Remove ${kind} mapping ${index + 1}`}
            onClick={() => onChange(mappings.filter((_, i) => i !== index))}
          >
            <X className="size-4" />
          </Button>
        </div>
      ))}
      <Button
        type="button"
        variant="outline"
        size="sm"
        onClick={() =>
          onChange([...mappings, { claimValue: "", targetID: "" }])
        }
      >
        <Plus className="size-4" />
        Add {title} Mapping
      </Button>
    </fieldset>
  );
}

/** The choices by name, and the selected one even when it isn't among them. */
function TargetOptions({
  kind,
  query,
  selected,
}: {
  kind: MappingKind;
  query: TargetQuery;
  selected: string;
}) {
  const isListed = query.data?.some(({ id }) => id === selected);
  return (
    <>
      {query.data?.map(({ id, name }) => (
        <option key={id} value={id}>
          {name}
        </option>
      ))}
      {selected && !isListed && (
        <option value={selected}>
          {query.data ? `Unknown ${kind} (${selected})` : "Loading…"}
        </option>
      )}
    </>
  );
}
