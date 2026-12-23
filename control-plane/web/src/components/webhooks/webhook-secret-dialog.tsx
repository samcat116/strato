"use client";

import { CopyableCode } from "@/components/ui/copyable-code";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import type { WebhookWithSecret } from "@/types/api";

interface WebhookSecretDialogProps {
  /** The create/rotate result to reveal; null keeps the dialog closed. */
  result: WebhookWithSecret | null;
  /** Whether the secret comes from a rotation (vs. initial creation). */
  rotated?: boolean;
  onClose: () => void;
}

/**
 * One-time reveal of a webhook signing secret after create or rotate. The
 * secret is stored hashed server-side and can never be shown again.
 */
export function WebhookSecretDialog({
  result,
  rotated = false,
  onClose,
}: WebhookSecretDialogProps) {
  return (
    <Dialog
      open={!!result}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <DialogContent className="bg-card border-border text-foreground">
        <DialogHeader>
          <DialogTitle>
            {rotated ? "Signing Secret Rotated" : "Webhook Created"}
          </DialogTitle>
          <DialogDescription className="text-muted-foreground">
            Copy the signing secret now — it won&apos;t be shown again
          </DialogDescription>
        </DialogHeader>

        <div className="space-y-4 py-4">
          {result && (
            <CopyableCode
              label={`Signing secret for ${result.subscription.name}`}
              value={result.signingSecret}
              copyLabel="Copy signing secret"
              toastMessage="Signing secret copied to clipboard"
            />
          )}

          <div className="p-4 bg-info/10 rounded-lg border border-info/30">
            <p className="text-sm text-info">
              <strong>Important:</strong> Store this secret in your receiving
              service now and use it to verify the signature on incoming
              deliveries. It cannot be retrieved again after you close this
              dialog{rotated ? ", and the previous secret no longer works" : ""}
              .
            </p>
          </div>

          <DialogFooter>
            <Button className="bg-primary hover:bg-primary/90" onClick={onClose}>
              Done
            </Button>
          </DialogFooter>
        </div>
      </DialogContent>
    </Dialog>
  );
}
