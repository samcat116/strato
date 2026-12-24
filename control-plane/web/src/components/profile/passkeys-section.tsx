"use client";

import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { confirmAction } from "@/providers/confirmation-provider";

import { useState } from "react";
import { Check, KeyRound, Loader2, Pencil, Plus, Trash2, X } from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { formatShortDate } from "@/lib/format-time";
import { TableCell, TableRow } from "@/components/ui/table";
import {
  passkeyErrorMessage,
  useAddPasskey,
  useDeletePasskey,
  usePasskeys,
  useRenamePasskey,
} from "@/lib/hooks";
import { useAuth } from "@/providers";
import { toast } from "sonner";
import type { Passkey } from "@/types/api";

/** Rename in place: the label is the only editable field on a credential. */
function NameCell({ passkey }: { passkey: Passkey }) {
  const rename = useRenamePasskey();
  const [editing, setEditing] = useState(false);
  const [value, setValue] = useState(passkey.name ?? "");

  const save = async () => {
    const trimmed = value.trim();
    try {
      await rename.mutateAsync({ id: passkey.id, name: trimmed || null });
      setEditing(false);
    } catch (error) {
      toast.error(passkeyErrorMessage(error, "Failed to rename passkey"));
    }
  };

  if (!editing) {
    return (
      <div className="flex items-center gap-2">
        <KeyRound className="h-4 w-4 shrink-0 text-muted-foreground" />
        <span className={passkey.name ? "" : "text-muted-foreground"}>
          {passkey.name || "Unnamed passkey"}
        </span>
        <RowAction
          icon={Pencil}
          label="Rename passkey"
          title="Rename"
          onClick={() => {
            setValue(passkey.name ?? "");
            setEditing(true);
          }}
        />
      </div>
    );
  }

  return (
    <div className="flex items-center gap-2">
      <Input
        autoFocus
        value={value}
        maxLength={64}
        placeholder="e.g. MacBook Touch ID"
        className="h-8 w-56"
        onChange={(e) => setValue(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Enter") save();
          if (e.key === "Escape") setEditing(false);
        }}
      />
      <RowAction
        icon={Check}
        label="Save name"
        title="Save"
        onClick={save}
        busy={rename.isPending}
      />
      <RowAction
        icon={X}
        label="Cancel rename"
        title="Cancel"
        onClick={() => setEditing(false)}
      />
    </div>
  );
}

export function PasskeysSection() {
  const { user, isWebAuthnSupported } = useAuth();
  const { data: passkeys = [], isLoading } = usePasskeys();
  const addPasskey = useAddPasskey();
  const deletePasskey = useDeletePasskey();
  const [pendingId, setPendingId] = useState<string | null>(null);

  // Mirrors the server's guard: passkeys are the only local sign-in method, so
  // the last one can't be removed unless the account can also sign in via OIDC.
  const canRemoveLast = user?.source === "oidc";

  const handleAdd = async () => {
    try {
      await addPasskey.mutateAsync(undefined);
      toast.success("Passkey added");
    } catch (error) {
      toast.error(passkeyErrorMessage(error, "Failed to add passkey"));
    }
  };

  const handleDelete = async (passkey: Passkey) => {
    const label = passkey.name || "this passkey";
    if (
      !await confirmAction(
        `Remove ${label}? The device it lives on will no longer be able to sign in.`
      )
    ) {
      return;
    }

    setPendingId(passkey.id);
    try {
      await deletePasskey.mutateAsync(passkey.id);
      toast.success("Passkey removed");
    } catch (error) {
      toast.error(passkeyErrorMessage(error, "Failed to remove passkey"));
    } finally {
      setPendingId(null);
    }
  };

  return (
    <Card className="bg-card border-border">
      <CardHeader className="flex flex-row items-center justify-between space-y-0">
        <div>
          <CardTitle className="text-lg font-semibold text-foreground">
            Passkeys
          </CardTitle>
          <p className="text-sm text-muted-foreground">
            Sign in without a password. Add one per device you use.
          </p>
        </div>
        <Button
          onClick={handleAdd}
          disabled={!isWebAuthnSupported || addPasskey.isPending}
        >
          {addPasskey.isPending ? (
            <Loader2 className="h-4 w-4 animate-spin" />
          ) : (
            <Plus className="h-4 w-4" />
          )}
          Add Passkey
        </Button>
      </CardHeader>
      <CardContent>
        {!isWebAuthnSupported && (
          <p className="mb-4 text-sm text-muted-foreground">
            This browser doesn&apos;t support passkeys, so new ones can&apos;t be
            added here.
          </p>
        )}

        <ResourceTable
          columns={["Name", "Type", "Added", "Last used"]}
          isLoading={isLoading}
          isEmpty={passkeys.length === 0}
          emptyMessage="No passkeys yet."
        >
          {passkeys.map((passkey) => {
            const isLast = passkeys.length === 1;
            const blocked = isLast && !canRemoveLast;
            return (
              <TableRow key={passkey.id}>
                <TableCell>
                  <NameCell passkey={passkey} />
                </TableCell>
                <TableCell>
                  <Badge variant="secondary">
                    {passkey.backedUp ? "Synced" : "Device-bound"}
                  </Badge>
                </TableCell>
                <TableCell className="text-muted-foreground">
                  {formatShortDate(passkey.createdAt)}
                </TableCell>
                <TableCell className="text-muted-foreground">
                  {formatShortDate(passkey.lastUsedAt)}
                </TableCell>
                <TableCell className="text-right">
                  <RowAction
                    icon={Trash2}
                    label="Remove passkey"
                    title={
                      blocked
                        ? "Add another passkey before removing your only one"
                        : "Remove passkey"
                    }
                    onClick={() => handleDelete(passkey)}
                    disabled={blocked}
                    busy={pendingId === passkey.id}
                  />
                </TableCell>
              </TableRow>
            );
          })}
        </ResourceTable>
      </CardContent>
    </Card>
  );
}
