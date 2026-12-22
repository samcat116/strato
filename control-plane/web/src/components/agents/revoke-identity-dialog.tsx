"use client";

import { useState, type ReactNode } from "react";

import { FormDialog } from "@/components/ui/form-dialog";
import { ApiError } from "@/lib/api/client";

/**
 * Confirms removing a node or its enrollment, both of which revoke the node's
 * SPIRE identity. When the control plane can't do that it refuses and names the
 * parameter that overrides it, and only then does this offer to go ahead. Mount
 * it to open it.
 */
export function RevokeIdentityDialog({
  title,
  description,
  submitLabel,
  successMessage,
  errorFallback,
  onRevoke,
  onClose,
}: {
  title: string;
  description: ReactNode;
  submitLabel: string;
  successMessage: string;
  errorFallback: string;
  onRevoke: (skipSpireDeprovision: boolean) => Promise<unknown>;
  onClose: () => void;
}) {
  const [identityError, setIdentityError] = useState<string | null>(null);
  const [skip, setSkip] = useState(false);

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={title}
      description={description}
      submitLabel={submitLabel}
      pendingLabel="Removing…"
      destructive
      onSubmit={async () => {
        try {
          await onRevoke(skip);
        } catch (error) {
          if (
            error instanceof ApiError &&
            error.message.includes("skipSpireDeprovision")
          ) {
            setIdentityError(error.message);
            throw new Error("The node's identity couldn't be revoked");
          }
          throw error;
        }
      }}
      successMessage={successMessage}
      errorFallback={errorFallback}
    >
      {identityError && (
        <div className="space-y-3 rounded-lg border border-warning/30 bg-warning/10 p-4 text-sm">
          <p className="break-words text-muted-foreground">{identityError}</p>
          <label className="flex items-start gap-2">
            <input
              type="checkbox"
              className="mt-0.5"
              checked={skip}
              onChange={(event) => setSkip(event.target.checked)}
            />
            I removed this node&apos;s SPIRE entries myself, so continue without
            revoking them.
          </label>
        </div>
      )}
    </FormDialog>
  );
}
