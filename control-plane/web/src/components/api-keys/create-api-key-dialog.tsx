"use client";

import { useState } from "react";
import { Copy, Check } from "lucide-react";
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
import { Label } from "@/components/ui/label";
import { useCreateAPIKey } from "@/lib/hooks";
import { errorMessage } from "@/lib/errors";
import { formatDateTime } from "@/lib/format-time";
import { toast } from "sonner";
import type { CreateAPIKeyResponse, CredentialRestriction } from "@/types/api";

interface CreateAPIKeyDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
}

/**
 * The two shapes worth a preset. Anything finer is an action list, which is
 * what the "Specific actions" option is for — the point of STR-115 is that the
 * vocabulary is the real IAM one, not three fixed tiers.
 */
type AccessMode = "full" | "readOnly" | "custom";

const ACCESS_MODES: { value: AccessMode; label: string; description: string }[] = [
  {
    value: "full",
    label: "Full access",
    description: "Everything you can do. The key is still bound by your own role bindings.",
  },
  {
    value: "readOnly",
    label: "Read only",
    description:
      "Every action whose name says it reads — no starts, no writes, no console. Stays current as actions are added.",
  },
  {
    value: "custom",
    label: "Specific actions",
    description: "A comma-separated list, e.g. vm:read, vm:start, volume:*, read",
  },
];

export function CreateAPIKeyDialog({
  open,
  onOpenChange,
}: CreateAPIKeyDialogProps) {
  const createKey = useCreateAPIKey();
  const [name, setName] = useState("");
  const [accessMode, setAccessMode] = useState<AccessMode>("full");
  const [customActions, setCustomActions] = useState("");
  const [nodeType, setNodeType] = useState("");
  const [nodeId, setNodeId] = useState("");
  const [expiresInDays, setExpiresInDays] = useState("");
  const [createdKey, setCreatedKey] = useState<CreateAPIKeyResponse | null>(
    null
  );
  const [copied, setCopied] = useState(false);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    if (!name.trim()) {
      toast.error("Please enter a name for the API key");
      return;
    }

    // `read` is a pattern the server resolves on every check, not a list
    // expanded here: a key minted read-only today must pick up matching actions
    // added next release rather than freezing today's set into its row.
    const actions =
      accessMode === "full"
        ? ["*"]
        : accessMode === "readOnly"
          ? ["read"]
          : customActions
              .split(",")
              .map((action) => action.trim())
              .filter(Boolean);

    if (actions.length === 0) {
      toast.error("List at least one action, or choose a preset");
      return;
    }

    if (!!nodeType.trim() !== !!nodeId.trim()) {
      toast.error("A node scope needs both a resource type and an id");
      return;
    }

    // Omitting the restriction entirely is what "everything my owner can do"
    // means on the wire — sending `["*"]` says the same thing, but only when
    // there is no node scope alongside it.
    const restriction: CredentialRestriction | undefined =
      accessMode === "full" && !nodeType.trim()
        ? undefined
        : {
            actions,
            ...(nodeType.trim()
              ? { nodeType: nodeType.trim(), nodeId: nodeId.trim() }
              : {}),
          };

    const days = expiresInDays.trim() ? parseInt(expiresInDays, 10) : undefined;
    if (days !== undefined && (isNaN(days) || days < 1 || days > 365)) {
      toast.error("Expiration must be between 1 and 365 days");
      return;
    }

    try {
      const key = await createKey.mutateAsync({
        name: name.trim(),
        restriction,
        expiresInDays: days,
      });
      setCreatedKey(key);
    } catch (error) {
      toast.error(
        errorMessage(error, "Failed to create API key")
      );
    }
  };

  const handleCopy = async () => {
    if (!createdKey) return;
    await navigator.clipboard.writeText(createdKey.key);
    setCopied(true);
    toast.success("API key copied to clipboard");
    setTimeout(() => setCopied(false), 2000);
  };

  const handleClose = () => {
    onOpenChange(false);
    // Reset state after close animation
    setTimeout(() => {
      setName("");
      setAccessMode("full");
      setCustomActions("");
      setNodeType("");
      setNodeId("");
      setExpiresInDays("");
      setCreatedKey(null);
      setCopied(false);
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
            <div className="p-4 bg-background rounded-lg border border-border">
              <Label className="text-muted-foreground text-sm">Your new API key</Label>
              <div className="flex items-start gap-2 mt-2">
                <code className="flex-1 min-w-0 p-2 bg-gray-950 rounded text-sm text-green-400 font-mono whitespace-pre-wrap break-all">
                  {createdKey.key}
                </code>
                <Button
                  size="sm"
                  variant="outline"
                  className="border-input shrink-0"
                  onClick={handleCopy}
                >
                  {copied ? (
                    <Check className="h-4 w-4 text-success" />
                  ) : (
                    <Copy className="h-4 w-4" />
                  )}
                </Button>
              </div>
            </div>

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

            <fieldset className="space-y-0.5">
              <legend className="text-sm font-medium">Access</legend>
              {ACCESS_MODES.map((mode) => (
                <label
                  key={mode.value}
                  className="flex cursor-pointer items-start gap-3 rounded-md p-2 hover:bg-accent/60"
                >
                  <input
                    type="radio"
                    name="accessMode"
                    checked={accessMode === mode.value}
                    onChange={() => setAccessMode(mode.value)}
                    className="mt-0.5 size-4 shrink-0 accent-primary"
                  />
                  <span>
                    <span className="block text-sm">{mode.label}</span>
                    <span className="block text-xs text-muted-foreground">
                      {mode.description}
                    </span>
                  </span>
                </label>
              ))}
              {accessMode === "custom" && (
                <Input
                  id="customActions"
                  aria-label="Allowed actions"
                  placeholder="vm:read, vm:start, volume:*"
                  value={customActions}
                  onChange={(e) => setCustomActions(e.target.value)}
                  className="font-mono"
                />
              )}
            </fieldset>

            <fieldset className="space-y-2">
              <legend className="text-sm font-medium">
                Limit to one resource (optional)
              </legend>
              <div className="grid grid-cols-[1fr_2fr] gap-2">
                <Input
                  id="nodeType"
                  aria-label="Resource type"
                  placeholder="project"
                  value={nodeType}
                  onChange={(e) => setNodeType(e.target.value)}
                  className="font-mono"
                />
                <Input
                  id="nodeId"
                  aria-label="Resource ID"
                  placeholder="resource id"
                  value={nodeId}
                  onChange={(e) => setNodeId(e.target.value)}
                  className="font-mono"
                />
              </div>
              <p className="text-xs text-muted-foreground">
                The key can only act on this resource and everything beneath it
                — a CI token for one project, say.
              </p>
            </fieldset>
          </DialogForm>
        )}
      </DialogContent>
    </Dialog>
  );
}
