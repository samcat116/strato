import type { ComponentProps, ReactNode } from "react";

import { cn } from "@/lib/utils";

/**
 * The form inside a dialog: fields on top, buttons underneath. When the window
 * is too short for the fields, only they scroll, so the dialog's title and
 * buttons stay in view.
 */
export function DialogForm({
  footer,
  disabled,
  className,
  bodyClassName,
  children,
  ...props
}: ComponentProps<"form"> & {
  /** Usually a `DialogSubmitFooter`. */
  footer: ReactNode;
  /** Disables every field, for while the request is in flight. */
  disabled?: boolean;
  bodyClassName?: string;
}) {
  return (
    <form
      className={cn("flex min-h-0 flex-1 flex-col gap-4", className)}
      {...props}
    >
      {/* The negative margin leaves room for focus rings at the edges and puts
          the scrollbar, when there is one, at the edge of the dialog. */}
      <div
        data-slot="dialog-form-body"
        className="-mx-6 min-h-0 flex-1 overflow-y-auto px-6 py-1"
      >
        <fieldset
          disabled={disabled}
          className={cn("min-w-0 space-y-4", bodyClassName)}
        >
          {children}
        </fieldset>
      </div>
      {footer}
    </form>
  );
}
