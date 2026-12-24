"use client";

import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { formatDate, formatDateTime } from "@/lib/format-time";

import { errorMessage } from "@/lib/errors";

import { confirmAction } from "@/providers/confirmation-provider";

import { useState } from "react";
import { Pencil, Power, Trash2 } from "lucide-react";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { EditAPIKeyDialog } from "@/components/api-keys/edit-api-key-dialog";
import { useRevokeAPIKey, useUpdateAPIKey } from "@/lib/hooks";
import { toast } from "sonner";
import { CredentialRestrictionBadges } from "@/components/credentials/credential-restriction-badges";
import type { APIKey } from "@/types/api";

interface APIKeyTableProps {
  apiKeys: APIKey[];
  isLoading?: boolean;
}

function isExpired(key: APIKey): boolean {
  return !!key.expiresAt && new Date(key.expiresAt).getTime() < Date.now();
}

export function APIKeyTable({ apiKeys, isLoading }: APIKeyTableProps) {
  const revokeKey = useRevokeAPIKey();
  const updateKey = useUpdateAPIKey();
  const [pendingId, setPendingId] = useState<string | null>(null);
  const [togglingId, setTogglingId] = useState<string | null>(null);
  const [editing, setEditing] = useState<APIKey | null>(null);

  const handleToggle = async (key: APIKey) => {
    setTogglingId(key.id);
    try {
      await updateKey.mutateAsync({
        id: key.id,
        data: { isActive: !key.isActive },
      });
      toast.success(
        `API key "${key.name}" turned ${key.isActive ? "off" : "on"}`
      );
    } catch (error) {
      toast.error(errorMessage(error, "Failed to update API key"));
    } finally {
      setTogglingId(null);
    }
  };

  const handleRevoke = async (key: APIKey) => {
    if (
      !await confirmAction(
        `Revoke API key "${key.name}"? Any client using it will immediately lose access. This cannot be undone.`
      )
    ) {
      return;
    }

    setPendingId(key.id);
    try {
      await revokeKey.mutateAsync(key.id);
      toast.success(`API key "${key.name}" revoked`);
    } catch (error) {
      toast.error(
        errorMessage(error, "Failed to revoke API key")
      );
    } finally {
      setPendingId(null);
    }
  };

  return (
    <>
      <ResourceTable
        columns={[
          "Name",
          "Key",
          "Access",
          "Status",
          "Created",
          "Expires",
          "Last Used",
        ]}
        isLoading={isLoading}
        isEmpty={apiKeys.length === 0}
        emptyMessage="No API keys yet. Create one to access the Strato API programmatically."
      >
        {apiKeys.map((key) => {
          const expired = isExpired(key);
          return (
            <TableRow key={key.id}>
              <TableCell>
                <span className="font-medium text-foreground">{key.name}</span>
              </TableCell>
              <TableCell className="text-foreground/80 font-mono text-sm">
                {key.keyPrefix}
              </TableCell>
              <TableCell>
                <CredentialRestrictionBadges restriction={key.restriction} />
              </TableCell>
              <TableCell>
                {expired ? (
                  <Badge className="bg-warning/10 text-warning border-transparent">
                    Expired
                  </Badge>
                ) : key.isActive ? (
                  <Badge className="bg-success/10 text-success border-transparent">
                    Active
                  </Badge>
                ) : (
                  <Badge className="bg-muted text-foreground/80 border-transparent">
                    Off
                  </Badge>
                )}
              </TableCell>
              <TableCell className="text-muted-foreground text-sm">
                {key.createdAt
                  ? formatDate(key.createdAt)
                  : "—"}
              </TableCell>
              <TableCell className="text-muted-foreground text-sm">
                {key.expiresAt
                  ? formatDate(key.expiresAt)
                  : "Never"}
              </TableCell>
              <TableCell className="text-muted-foreground text-sm">
                {key.lastUsedAt
                  ? formatDateTime(key.lastUsedAt)
                  : "Never"}
              </TableCell>
              <TableCell className="text-right">
                <RowAction
                  icon={Power}
                  label={`Turn ${key.name} ${key.isActive ? "off" : "on"}`}
                  title={
                    expired
                      ? "This key has expired"
                      : key.isActive
                        ? "Turn off"
                        : "Turn on"
                  }
                  onClick={() => handleToggle(key)}
                  disabled={expired}
                  busy={togglingId === key.id}
                />
                <RowAction
                  icon={Pencil}
                  label={`Edit ${key.name}`}
                  title="Edit"
                  onClick={() => setEditing(key)}
                />
                <RowAction
                  icon={Trash2}
                  label={`Revoke ${key.name}`}
                  title="Revoke"
                  onClick={() => handleRevoke(key)}
                  destructive
                  busy={pendingId === key.id}
                />
              </TableCell>
            </TableRow>
          );
        })}
      </ResourceTable>
      {editing && (
        <EditAPIKeyDialog
          key={editing.id}
          apiKey={editing}
          onOpenChange={(open) => !open && setEditing(null)}
        />
      )}
    </>
  );
}
