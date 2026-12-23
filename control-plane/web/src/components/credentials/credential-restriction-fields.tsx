import { Input } from "@/components/ui/input";
import type { CredentialRestriction } from "@/types/api";

/**
 * The two shapes worth a preset. Anything finer is an action list, which is
 * what the "Specific actions" option is for — the point of STR-115 is that the
 * vocabulary is the real IAM one, not three fixed tiers.
 */
type AccessMode = "full" | "readOnly" | "custom";

const ACCESS_MODES: { value: AccessMode; label: string; description: string }[] = [
  {
    value: "full",
    label: "Full access",
    description: "Everything you can do. The key is still bound by your own role bindings.",
  },
  {
    value: "readOnly",
    label: "Read only",
    description:
      "Every action whose name says it reads — no starts, no writes, no console. Stays current as actions are added.",
  },
  {
    value: "custom",
    label: "Specific actions",
    description: "A comma-separated list, e.g. vm:read, vm:start, volume:*, read",
  },
];

/** A restriction as typed. */
export interface CredentialRestrictionDraft {
  mode: AccessMode;
  /** Comma-separated, for the "Specific actions" mode. */
  customActions: string;
  nodeType: string;
  nodeId: string;
}

export const UNRESTRICTED: CredentialRestrictionDraft = {
  mode: "full",
  customActions: "",
  nodeType: "",
  nodeId: "",
};

/** An existing credential's restriction, ready to edit. */
export function restrictionDraft(
  restriction: CredentialRestriction | undefined
): CredentialRestrictionDraft {
  const actions = restriction?.actions ?? ["*"];
  const only = actions.length === 1 ? actions[0] : undefined;
  const mode = only === "*" ? "full" : only === "read" ? "readOnly" : "custom";
  return {
    mode,
    customActions: mode === "custom" ? actions.join(", ") : "",
    nodeType: restriction?.nodeType ?? "",
    nodeId: restriction?.nodeId ?? "",
  };
}

/**
 * The restriction as the API takes it. Throws with what to fix if it is
 * incomplete.
 *
 * `read` is a pattern the server resolves on every check, not a list expanded
 * here: a read-only credential must pick up matching actions added next release
 * rather than freezing today's set into its row.
 */
export function restrictionFromDraft(
  draft: CredentialRestrictionDraft
): CredentialRestriction {
  const actions =
    draft.mode === "full"
      ? ["*"]
      : draft.mode === "readOnly"
        ? ["read"]
        : draft.customActions
            .split(",")
            .map((action) => action.trim())
            .filter(Boolean);
  if (actions.length === 0) {
    throw new Error("List at least one action, or choose a preset");
  }

  const nodeType = draft.nodeType.trim();
  const nodeId = draft.nodeId.trim();
  if (!!nodeType !== !!nodeId) {
    throw new Error("A node scope needs both a resource type and an id");
  }
  return nodeType ? { actions, nodeType, nodeId } : { actions };
}

/** What a credential may do and where, shared by the dialogs that issue one. */
export function CredentialRestrictionFields({
  value,
  onChange,
}: {
  value: CredentialRestrictionDraft;
  onChange: (value: CredentialRestrictionDraft) => void;
}) {
  const set = (changes: Partial<CredentialRestrictionDraft>) =>
    onChange({ ...value, ...changes });

  return (
    <>
      <fieldset className="space-y-0.5">
        <legend className="text-sm font-medium">Access</legend>
        {ACCESS_MODES.map((mode) => (
          <label
            key={mode.value}
            className="flex cursor-pointer items-start gap-3 rounded-md p-2 hover:bg-accent/60"
          >
            <input
              type="radio"
              name="accessMode"
              checked={value.mode === mode.value}
              onChange={() => set({ mode: mode.value })}
              className="mt-0.5 size-4 shrink-0 accent-primary"
            />
            <span>
              <span className="block text-sm">{mode.label}</span>
              <span className="block text-xs text-muted-foreground">
                {mode.description}
              </span>
            </span>
          </label>
        ))}
        {value.mode === "custom" && (
          <Input
            id="customActions"
            aria-label="Allowed actions"
            placeholder="vm:read, vm:start, volume:*"
            value={value.customActions}
            onChange={(e) => set({ customActions: e.target.value })}
            className="font-mono"
          />
        )}
      </fieldset>

      <fieldset className="space-y-2">
        <legend className="text-sm font-medium">
          Limit to one resource (optional)
        </legend>
        <div className="grid grid-cols-[1fr_2fr] gap-2">
          <Input
            id="nodeType"
            aria-label="Resource type"
            placeholder="project"
            value={value.nodeType}
            onChange={(e) => set({ nodeType: e.target.value })}
            className="font-mono"
          />
          <Input
            id="nodeId"
            aria-label="Resource ID"
            placeholder="resource id"
            value={value.nodeId}
            onChange={(e) => set({ nodeId: e.target.value })}
            className="font-mono"
          />
        </div>
        <p className="text-xs text-muted-foreground">
          The key can only act on this resource and everything beneath it
          — a CI token for one project, say.
        </p>
      </fieldset>
    </>
  );
}
