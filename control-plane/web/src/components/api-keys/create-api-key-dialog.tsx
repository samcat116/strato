"use client";

import { useState } from "react";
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
import { DialogForm } from "@/components/ui/dialog-form";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import {
  CredentialRestrictionFields,
  UNRESTRICTED,
  restrictionFromDraft,
} from "@/components/credentials/credential-restriction-fields";
import { useCreateAPIKey } from "@/lib/hooks";
import { errorMessage } from "@/lib/errors";
import { formatDateTime } from "@/lib/format-time";
import { toast } from "sonner";
import type { CreateAPIKeyResponse } from "@/types/api";

interface CreateAPIKeyDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
}

export function CreateAPIKeyDialog({
  open,
  onOpenChange,
}: CreateAPIKeyDialogProps) {
  const createKey = useCreateAPIKey();
  const [name, setName] = useState("");
  const [restriction, setRestriction] = useState(UNRESTRICTED);
  const [expiresInDays, setExpiresInDays] = useState("");
  const [createdKey, setCreatedKey] = useState<CreateAPIKeyResponse | null>(
    null
  );

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    if (!name.trim()) {
      toast.error("Please enter a name for the API key");
      return;
    }

    const days = expiresInDays.trim() ? parseInt(expiresInDays, 10) : undefined;
    if (days !== undefined && (isNaN(days) || days < 1 || days > 365)) {
      toast.error("Expiration must be between 1 and 365 days");
      return;
    }

    try {
      const key = await createKey.mutateAsync({
        name: name.trim(),
        restriction: restrictionFromDraft(restriction),
        expiresInDays: days,
      });
      setCreatedKey(key);
    } catch (error) {
      toast.error(
        errorMessage(error, "Failed to create API key")
      );
    }
  };

  const handleClose = () => {
    onOpenChange(false);
    // Reset state after close animation
    setTimeout(() => {
      setName("");
      setRestriction(UNRESTRICTED);
      setExpiresInDays("");
      setCreatedKey(null);
    }, 200);
  };

  return (
    <Dialog open={open} onOpenChange={handleClose}>
      <DialogContent size="lg">
        <DialogHeader>
          <DialogTitle>
            {createdKey ? "API Key Created" : "Create API Key"}
          </DialogTitle>
          <DialogDescription className="text-muted-foreground">
            {createdKey
              ? "Copy your API key now — it won't be shown again"
              : "Create a new API key to access the Strato API"}
          </DialogDescription>
        </DialogHeader>

        {createdKey ? (
          <div className="space-y-4 py-4 min-w-0">
            <CopyableCode
              label="Your new API key"
              value={createdKey.key}
              copyLabel="Copy API key"
              toastMessage="API key copied to clipboard"
              wrap
            />

            <div className="p-4 bg-info/10 rounded-lg border border-info/30">
              <p className="text-sm text-info">
                <strong>Important:</strong> Store this key somewhere safe. For
                security reasons, it cannot be retrieved again after you close
                this dialog.
              </p>
              {createdKey.expiresAt && (
                <p className="text-sm text-muted-foreground mt-2">
                  Expires: {formatDateTime(createdKey.expiresAt)}
                </p>
              )}
            </div>

            <DialogFooter>
              <Button
                className="bg-primary hover:bg-primary/90"
                onClick={handleClose}
              >
                Done
              </Button>
            </DialogFooter>
          </div>
        ) : (
          <DialogForm
            onSubmit={handleSubmit}
            disabled={createKey.isPending}
            footer={
              <DialogSubmitFooter
                submitLabel="Create Key"
                pendingLabel="Creating..."
                isPending={createKey.isPending}
                onCancel={handleClose}
              />
            }
          >
            <div className="grid gap-4 sm:grid-cols-[2fr_1fr]">
              <Field id="keyName" label="Name">
                <Input
                  id="keyName"
                  placeholder="e.g. CI pipeline"
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                />
              </Field>
              <Field id="expiresInDays" label="Expiration (days)">
                <Input
                  id="expiresInDays"
                  type="number"
                  min="1"
                  max="365"
                  placeholder="Never expires"
                  value={expiresInDays}
                  onChange={(e) => setExpiresInDays(e.target.value)}
                />
              </Field>
            </div>

            <CredentialRestrictionFields
              value={restriction}
              onChange={setRestriction}
            />
          </DialogForm>
        )}
      </DialogContent>
    </Dialog>
  );
}
