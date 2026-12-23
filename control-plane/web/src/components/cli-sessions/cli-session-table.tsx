"use client";

import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { formatDate, formatDateTime } from "@/lib/format-time";

import { errorMessage } from "@/lib/errors";

import { confirmAction } from "@/providers/confirmation-provider";

import { useState } from "react";
import { Trash2 } from "lucide-react";
import { TableCell, TableRow } from "@/components/ui/table";
import { useRevokeCLISession } from "@/lib/hooks";
import { CredentialRestrictionBadges } from "@/components/credentials/credential-restriction-badges";
import { toast } from "sonner";
import type { CLISession } from "@/types/api";

interface CLISessionTableProps {
  sessions: CLISession[];
  isLoading?: boolean;
}

export function CLISessionTable({ sessions, isLoading }: CLISessionTableProps) {
  const revokeSession = useRevokeCLISession();
  const [pendingId, setPendingId] = useState<string | null>(null);

  const handleRevoke = async (session: CLISession) => {
    if (
      !await confirmAction(
        `Revoke CLI session "${session.clientName}"? The CLI will be signed out immediately and must log in again.`
      )
    ) {
      return;
    }

    setPendingId(session.id);
    try {
      await revokeSession.mutateAsync(session.id);
      toast.success(`CLI session "${session.clientName}" revoked`);
    } catch (error) {
      toast.error(
        errorMessage(error, "Failed to revoke CLI session")
      );
    } finally {
      setPendingId(null);
    }
  };

  return (
    <ResourceTable
      columns={[
        "Device",
        "Token",
        "Access",
        "Signed In",
        "Last Used",
        "Expires",
      ]}
      isLoading={isLoading}
      isEmpty={sessions.length === 0}
      emptyMessage={
        <>
          No active CLI sessions. Run{" "}
          <code className="font-mono">strato login</code> to sign in from a
          terminal.
        </>
      }
    >
      {sessions.map((session) => (
        <TableRow key={session.id}>
          <TableCell>
            <span className="font-medium text-foreground">
              {session.clientName}
            </span>
            {session.lastUsedIP && (
              <span className="block text-xs text-muted-foreground">
                {session.lastUsedIP}
              </span>
            )}
          </TableCell>
          <TableCell className="text-foreground/80 font-mono text-sm">
            {session.accessTokenPrefix}
          </TableCell>
          <TableCell>
            <CredentialRestrictionBadges restriction={session.restriction} />
          </TableCell>
          <TableCell className="text-muted-foreground text-sm">
            {session.createdAt
              ? formatDateTime(session.createdAt)
              : "—"}
          </TableCell>
          <TableCell className="text-muted-foreground text-sm">
            {session.lastUsedAt
              ? formatDateTime(session.lastUsedAt)
              : "Never"}
          </TableCell>
          <TableCell className="text-muted-foreground text-sm">
            {formatDate(session.refreshTokenExpiresAt)}
          </TableCell>
          <TableCell className="text-right">
            <RowAction
              icon={Trash2}
              label={`Revoke ${session.clientName}`}
              title="Revoke"
              onClick={() => handleRevoke(session)}
              destructive
              busy={pendingId === session.id}
            />
          </TableCell>
        </TableRow>
      ))}
    </ResourceTable>
  );
}
