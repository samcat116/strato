import type { ReactNode } from "react";

import { WithInfo } from "@/components/ui/info-tip";
import { Label } from "@/components/ui/label";
import { cn } from "@/lib/utils";

/** A checkbox with its label beside it and optional help. */
export function CheckboxField({
  id,
  label,
  hint,
  info,
  checked,
  onCheckedChange,
  disabled,
  className,
}: {
  id: string;
  label: ReactNode;
  /** A few words under the label, or something people must not miss. */
  hint?: ReactNode;
  /** A longer explanation, behind an info icon beside the label. */
  info?: ReactNode;
  checked: boolean;
  onCheckedChange: (checked: boolean) => void;
  disabled?: boolean;
  className?: string;
}) {
  return (
    <div className={cn("flex items-start gap-2", className)}>
      <input
        id={id}
        type="checkbox"
        checked={checked}
        onChange={(event) => onCheckedChange(event.target.checked)}
        disabled={disabled}
        aria-describedby={hint != null ? `${id}-hint` : undefined}
        className="peer size-4 shrink-0 accent-primary"
      />
      <div className="min-w-0 space-y-1.5">
        <WithInfo label={label} info={info}>
          <Label htmlFor={id} className="leading-4">
            {label}
          </Label>
        </WithInfo>
        {hint != null && (
          <p id={`${id}-hint`} className="text-xs text-muted-foreground">
            {hint}
          </p>
        )}
      </div>
    </div>
  );
}
