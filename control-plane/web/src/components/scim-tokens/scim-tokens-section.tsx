"use client";

import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { formatDate, formatDateTime } from "@/lib/format-time";

import { useState } from "react";
import { Plus, Trash2, Power } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { CreateSCIMTokenDialog } from "./create-scim-token-dialog";
import {
  useSCIMTokens,
  useUpdateSCIMToken,
  useDeleteSCIMToken,
  scimTokenErrorMessage,
} from "@/lib/hooks/use-scim-tokens";
import { confirmAction } from "@/providers/confirmation-provider";
import { toast } from "sonner";
import type { SCIMToken } from "@/types/api";

interface SCIMTokensSectionProps {
  orgId: string;
  canManage: boolean;
}

function isExpired(token: SCIMToken): boolean {
  return !!token.expiresAt && new Date(token.expiresAt).getTime() < Date.now();
}

export function SCIMTokensSection({ orgId, canManage }: SCIMTokensSectionProps) {
  const [createOpen, setCreateOpen] = useState(false);
  const { data: tokens = [], isLoading } = useSCIMTokens(orgId, canManage);
  const updateToken = useUpdateSCIMToken(orgId);
  const deleteToken = useDeleteSCIMToken(orgId);
  const [togglePendingId, setTogglePendingId] = useState<string | null>(null);

  const handleToggleActive = async (token: SCIMToken) => {
    setTogglePendingId(token.id);
    try {
      await updateToken.mutateAsync({
        tokenId: token.id,
        data: { isActive: !token.isActive },
      });
      toast.success(
        `Token "${token.name}" ${token.isActive ? "deactivated" : "activated"}`
      );
    } catch (error) {
      toast.error(scimTokenErrorMessage(error, "Failed to update token"));
    } finally {
      setTogglePendingId(null);
    }
  };

  const handleDelete = async (token: SCIMToken) => {
    const confirmed = await confirmAction({
      title: `Delete ${token.name}?`,
      description:
        "Your identity provider will immediately lose access, and SCIM provisioning will stop working until you configure a new token. This can't be undone.",
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    try {
      await deleteToken.mutateAsync(token.id);
      toast.success(`Token "${token.name}" deleted`);
    } catch (error) {
      toast.error(scimTokenErrorMessage(error, "Failed to delete token"));
    }
  };

  return (
    <Card className="bg-card border-border">
      <CardHeader className="flex flex-row items-center justify-between space-y-0">
        <CardTitle className="text-lg font-semibold text-foreground">
          SCIM Provisioning Tokens
        </CardTitle>
        {canManage && (
          <Button
            size="sm"
            className="bg-primary hover:bg-primary/90"
            onClick={() => setCreateOpen(true)}
          >
            <Plus className="h-4 w-4" />
            Create Token
          </Button>
        )}
      </CardHeader>
      <CardContent>
        <p className="text-sm text-muted-foreground mb-4">
          Bearer tokens that let your identity provider (Okta, Entra ID, ...)
          provision and deprovision users in this organization via SCIM.
        </p>

        {!canManage ? (
          <p className="text-sm text-muted-foreground">
            You need admin rights to manage SCIM tokens.
          </p>
        ) : (
          <ResourceTable
            columns={["Name", "Token", "Status", "Expires", "Last Used"]}
            isLoading={isLoading}
            isEmpty={tokens.length === 0}
            emptyMessage="No SCIM tokens yet. Create one to connect your identity provider."
          >
            {tokens.map((token) => {
              const expired = isExpired(token);
              return (
                <TableRow key={token.id}>
                  <TableCell>
                    <span className="font-medium text-foreground">
                      {token.name}
                    </span>
                  </TableCell>
                  <TableCell className="text-foreground/80 font-mono text-sm">
                    {token.tokenPrefix}…
                  </TableCell>
                  <TableCell>
                    {expired ? (
                      <Badge className="bg-warning/10 text-warning border-transparent">
                        Expired
                      </Badge>
                    ) : token.isActive ? (
                      <Badge className="bg-success/10 text-success border-transparent">
                        Active
                      </Badge>
                    ) : (
                      <Badge className="bg-muted text-foreground/80 border-transparent">
                        Inactive
                      </Badge>
                    )}
                  </TableCell>
                  <TableCell className="text-muted-foreground text-sm">
                    {token.expiresAt
                      ? formatDate(token.expiresAt)
                      : "Never"}
                  </TableCell>
                  <TableCell className="text-muted-foreground text-sm">
                    {token.lastUsedAt
                      ? formatDateTime(token.lastUsedAt)
                      : "Never"}
                  </TableCell>
                  <TableCell className="text-right">
                    <div className="flex items-center justify-end gap-1">
                      <RowAction
                        icon={Power}
                        label={
                          token.isActive
                            ? `Deactivate ${token.name}`
                            : `Activate ${token.name}`
                        }
                        title={token.isActive ? "Deactivate" : "Activate"}
                        onClick={() => handleToggleActive(token)}
                        busy={togglePendingId === token.id}
                      />
                      <RowAction
                        icon={Trash2}
                        label={`Delete ${token.name}`}
                        title="Delete"
                        onClick={() => handleDelete(token)}
                        busy={deleteToken.isPending && deleteToken.variables === token.id}
                        destructive
                      />
                    </div>
                  </TableCell>
                </TableRow>
              );
            })}
          </ResourceTable>
        )}
      </CardContent>

      {canManage && (
        <CreateSCIMTokenDialog
          orgId={orgId}
          open={createOpen}
          onOpenChange={setCreateOpen}
        />
      )}
    </Card>
  );
}
