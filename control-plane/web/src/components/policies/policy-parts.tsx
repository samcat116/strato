import { X } from "lucide-react";
import type { ReactNode } from "react";

import { Badge } from "@/components/ui/badge";
import type { AccessPolicyEffect } from "@/types/api";
import { isNarrowed, itemKey, narrowingTexts, pathOf, typeLabel, type Named } from "./policy-model";

export function EffectBadge({ effect }: { effect: AccessPolicyEffect }) {
  return (
    <Badge
      variant="outline"
      className={
        effect === "block"
          ? "border-destructive/30 bg-destructive/10 text-destructive"
          : "border-success/30 bg-success/10 text-success"
      }
    >
      {effect === "block" ? "Block" : "Allow"}
    </Badge>
  );
}

/** One entry of a list in a policy, with a button that takes it out. */
export function Chip({
  label,
  detail,
  title,
  onRemove,
}: {
  label: string;
  detail?: string;
  title?: string;
  onRemove?: () => void;
}) {
  return (
    <li
      title={title}
      className="inline-flex max-w-full items-center gap-1.5 rounded-md border bg-muted px-2 py-1 text-sm"
    >
      <span className="min-w-0 truncate">{label}</span>
      {detail && <span className="shrink-0 text-xs text-muted-foreground">{detail}</span>}
      {onRemove && (
        <button
          type="button"
          onClick={onRemove}
          aria-label={`Remove ${label}`}
          className="-mr-1 shrink-0 rounded-sm p-0.5 text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring disabled:hidden"
        >
          <X aria-hidden="true" className="size-3.5" />
        </button>
      )}
    </li>
  );
}

/** Names in a table cell: a few, then how many more. */
export function NameList({ names, max = 3 }: { names: Named[]; max?: number }) {
  const shown = names.length > max ? names.slice(0, max - 1) : names;
  return (
    <ul className="space-y-0.5">
      {shown.map((item) => (
        <li key={itemKey(item)}>
          <div className="flex flex-wrap items-baseline gap-x-1.5">
            <span className="min-w-0 truncate" title={pathOf(item)}>
              {item.name ?? item.id}
            </span>
            <span className="text-xs text-muted-foreground">
              {typeLabel(item.type)}
              {item.project && ` in ${item.project}`}
            </span>
          </div>
          {isNarrowed(item) && (
            <p className="text-xs wrap-anywhere text-muted-foreground">
              Only {narrowingTexts(item).join(", ")}
            </p>
          )}
        </li>
      ))}
      {shown.length < names.length && (
        <li className="text-xs text-muted-foreground">
          and {names.length - shown.length} more
        </li>
      )}
    </ul>
  );
}

/** A labelled group of controls that isn't a single field. */
export function FieldGroup({
  label,
  children,
}: {
  label: ReactNode;
  children: ReactNode;
}) {
  return (
    <div className="space-y-2">
      <div className="text-sm font-medium">{label}</div>
      {children}
    </div>
  );
}
