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

interface FormDialogFrameProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: string;
  /** What happens on submit, when people should know before they do it. */
  description?: ReactNode;
  /** A longer explanation, behind an info icon beside the title. */
  info?: ReactNode;
  submitLabel: string;
  pendingLabel?: string;
  /** While true the fields are disabled and the dialog can't be closed. */
  isPending: boolean;
  disabled?: boolean;
  /** Style the submit button for an action that removes something. */
  destructive?: boolean;
  onSubmit: () => void;
  /** Use a wider size, with fields in columns, for more than about six fields. */
  size?: ComponentProps<typeof DialogContent>["size"];
  className?: string;
  children: ReactNode;
}

/**
 * The look of a `FormDialog` for a request that something else tracks, such as
 * `useAcceptedMutation`: the caller owns the pending state, the messages, and
 * closing the dialog on success.
 */
export function FormDialogFrame({
  open,
  onOpenChange,
  title,
  description,
  info,
  submitLabel,
  pendingLabel = "Saving…",
  isPending,
  disabled,
  destructive,
  onSubmit,
  size,
  className,
  children,
}: FormDialogFrameProps) {
  const handleSubmit = (event: FormEvent) => {
    event.preventDefault();
    // React portals bubble submits to the form around the dialog, if any.
    event.stopPropagation();
    if (isPending || disabled) return;
    onSubmit();
  };

  return (
    <Dialog open={open} onOpenChange={(next) => !isPending && onOpenChange(next)}>
      <DialogContent size={size} className={className}>
        <DialogHeader>
          <DialogTitle info={info}>{title}</DialogTitle>
          {description != null ? (
            <DialogDescription>{description}</DialogDescription>
          ) : (
            // Read out when the dialog opens, as a visible description is.
            info != null && (
              <DialogDescription className="sr-only">{info}</DialogDescription>
            )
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

interface FormDialogProps
  extends Omit<FormDialogFrameProps, "isPending" | "onSubmit"> {
  /** Throw to keep the dialog open with the entered values and show why. */
  onSubmit: () => Promise<unknown>;
  successMessage: string;
  errorFallback: string;
}

/**
 * A dialog around one form: submits once, reports the outcome, and closes only
 * when the request succeeded.
 *
 * Give it a `key` (or mount it conditionally) so each opening starts from the
 * current values rather than from what was last typed.
 */
export function FormDialog({
  onOpenChange,
  onSubmit,
  successMessage,
  errorFallback,
  ...frame
}: FormDialogProps) {
  const [isPending, setIsPending] = useState(false);

  const submit = async () => {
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
    <FormDialogFrame
      {...frame}
      onOpenChange={onOpenChange}
      isPending={isPending}
      onSubmit={() => void submit()}
    />
  );
}
