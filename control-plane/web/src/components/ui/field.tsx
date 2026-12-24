import type { ReactNode } from "react";

import { Label } from "@/components/ui/label";
import { cn } from "@/lib/utils";

/** A labelled form control with optional help text, or what's wrong, underneath. */
export function Field({
  id,
  label,
  hint,
  error,
  className,
  children,
}: {
  /** The id of the control inside. */
  id: string;
  label: ReactNode;
  hint?: ReactNode;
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
      <Label htmlFor={id}>{label}</Label>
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
