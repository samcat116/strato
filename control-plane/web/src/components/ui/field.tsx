import type { ReactNode } from "react";

import { WithInfo } from "@/components/ui/info-tip";
import { Label } from "@/components/ui/label";
import { cn } from "@/lib/utils";

/** A labelled form control with optional help, or what's wrong with it. */
export function Field({
  id,
  label,
  hint,
  info,
  error,
  className,
  children,
}: {
  /** The id of the control inside. */
  id: string;
  label: ReactNode;
  /** A few words under the control, or something people must not miss. */
  hint?: ReactNode;
  /** A longer explanation, behind an info icon beside the label. */
  info?: ReactNode;
  /**
   * Takes the hint's place while set. Give the control
   * `aria-describedby={`${id}-error`}` along with `aria-invalid`.
   */
  error?: string | null;
  className?: string;
  children: ReactNode;
}) {
  return (
    <div className={cn("space-y-2", className)}>
      <WithInfo label={label} info={info}>
        <Label htmlFor={id}>{label}</Label>
      </WithInfo>
      {children}
      {error ? (
        <p id={`${id}-error`} role="alert" className="text-xs text-destructive">
          {error}
        </p>
      ) : (
        hint != null && <p className="text-xs text-muted-foreground">{hint}</p>
      )}
    </div>
  );
}
