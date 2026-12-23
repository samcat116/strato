"use client";

import { useState, type ComponentProps, type FormEvent, type ReactNode } from "react";
import { toast } from "sonner";

import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { DialogForm } from "@/components/ui/dialog-form";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { errorMessage } from "@/lib/errors";

interface FormDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: string;
  description?: ReactNode;
  submitLabel: string;
  pendingLabel?: string;
  disabled?: boolean;
  /** Style the submit button for an action that removes something. */
  destructive?: boolean;
  /** Throw to keep the dialog open with the entered values and show why. */
  onSubmit: () => Promise<unknown>;
  successMessage: string;
  errorFallback: string;
  /** Use a wider size, with fields in columns, for more than about six fields. */
  size?: ComponentProps<typeof DialogContent>["size"];
  className?: string;
  children: ReactNode;
}

/**
 * A dialog around one form: submits once, reports the outcome, and closes only
 * when the request succeeded.
 *
 * Give it a `key` (or mount it conditionally) so each opening starts from the
 * current values rather than from what was last typed.
 */
export function FormDialog({
  open,
  onOpenChange,
  title,
  description,
  submitLabel,
  pendingLabel = "Saving…",
  disabled,
  destructive,
  onSubmit,
  successMessage,
  errorFallback,
  size,
  className,
  children,
}: FormDialogProps) {
  const [isPending, setIsPending] = useState(false);

  const handleSubmit = async (event: FormEvent) => {
    event.preventDefault();
    // React portals bubble submits to the form around the dialog, if any.
    event.stopPropagation();
    if (isPending || disabled) return;
    setIsPending(true);
    try {
      await onSubmit();
      toast.success(successMessage);
      onOpenChange(false);
    } catch (error) {
      toast.error(errorMessage(error, errorFallback));
    } finally {
      setIsPending(false);
    }
  };

  return (
    <Dialog open={open} onOpenChange={(next) => !isPending && onOpenChange(next)}>
      <DialogContent size={size} className={className}>
        <DialogHeader>
          <DialogTitle>{title}</DialogTitle>
          {description != null && (
            <DialogDescription>{description}</DialogDescription>
          )}
        </DialogHeader>
        <DialogForm
          onSubmit={handleSubmit}
          disabled={isPending}
          footer={
            <DialogSubmitFooter
              submitLabel={submitLabel}
              pendingLabel={pendingLabel}
              isPending={isPending}
              disabled={disabled}
              destructive={destructive}
              onCancel={() => onOpenChange(false)}
            />
          }
        >
          {children}
        </DialogForm>
      </DialogContent>
    </Dialog>
  );
}
