"use client";

import { CopyableCode } from "@/components/ui/copyable-code";
import {
  DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";

import { formatDateTime } from "@/lib/format-time";

import { useState } from "react";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  useCreateSCIMToken,
  scimTokenErrorMessage,
} from "@/lib/hooks/use-scim-tokens";
import { toast } from "sonner";
import type { CreateSCIMTokenResponse } from "@/types/api";

interface CreateSCIMTokenDialogProps {
  orgId: string;
  open: boolean;
  onOpenChange: (open: boolean) => void;
}

export function CreateSCIMTokenDialog({
  orgId,
  open,
  onOpenChange,
}: CreateSCIMTokenDialogProps) {
  const createToken = useCreateSCIMToken(orgId);
  const [name, setName] = useState("");
  const [expiresInDays, setExpiresInDays] = useState("");
  const [createdToken, setCreatedToken] =
    useState<CreateSCIMTokenResponse | null>(null);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    if (!name.trim()) {
      toast.error("Please enter a name for the token");
      return;
    }

    const days = expiresInDays.trim() ? parseInt(expiresInDays, 10) : undefined;
    if (days !== undefined && (isNaN(days) || days < 1)) {
      toast.error("Expiration must be a positive number of days");
      return;
    }

    try {
      const token = await createToken.mutateAsync({
        name: name.trim(),
        expiresInDays: days,
      });
      setCreatedToken(token);
    } catch (error) {
      toast.error(scimTokenErrorMessage(error, "Failed to create SCIM token"));
    }
  };

  const handleClose = () => {
    onOpenChange(false);
    // Reset state after close animation
    setTimeout(() => {
      setName("");
      setExpiresInDays("");
      setCreatedToken(null);
    }, 200);
  };

  return (
    <Dialog open={open} onOpenChange={handleClose}>
      <DialogContent className="bg-card border-border text-foreground max-h-[85vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle
            info={
              createdToken
                ? undefined
                : "A bearer token for your identity provider's SCIM provisioning integration."
            }
          >
            {createdToken ? "SCIM Token Created" : "Create SCIM Token"}
          </DialogTitle>
          {createdToken && (
            <DialogDescription>
              Copy your token now — it won&apos;t be shown again
            </DialogDescription>
          )}
        </DialogHeader>

        {createdToken ? (
          <div className="space-y-4 py-4">
            <CopyableCode
              label="Your new SCIM token"
              value={createdToken.token}
              copyLabel="Copy SCIM token"
              toastMessage="SCIM token copied to clipboard"
            />

            <div className="p-4 bg-info/10 rounded-lg border border-info/30">
              <p className="text-sm text-info">
                <strong>Important:</strong> Configure this token in your
                identity provider now. For security reasons, it cannot be
                retrieved again after you close this dialog.
              </p>
              {createdToken.expiresAt && (
                <p className="text-sm text-muted-foreground mt-2">
                  Expires: {formatDateTime(createdToken.expiresAt)}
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
          <form onSubmit={handleSubmit}>
            <div className="space-y-4 py-4">
              <div className="space-y-2">
                <Label htmlFor="scimTokenName" className="text-foreground">
                  Name
                </Label>
                <Input
                  id="scimTokenName"
                  placeholder="e.g. Okta provisioning"
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                  className="bg-background border-border text-foreground"
                  disabled={createToken.isPending}
                />
              </div>

              <div className="space-y-2">
                <Label htmlFor="scimTokenExpires" className="text-foreground">
                  Expiration (days)
                </Label>
                <Input
                  id="scimTokenExpires"
                  type="number"
                  min="1"
                  placeholder="Never expires"
                  value={expiresInDays}
                  onChange={(e) => setExpiresInDays(e.target.value)}
                  className="bg-background border-border text-foreground"
                  disabled={createToken.isPending}
                />
                <p className="text-xs text-muted-foreground">
                  Leave blank for a token that never expires.
                </p>
              </div>
            </div>

            <DialogSubmitFooter
              submitLabel="Create Token"
              pendingLabel="Creating..."
              isPending={createToken.isPending}
              onCancel={handleClose}
            />
          </form>
        )}
      </DialogContent>
    </Dialog>
  );
}
