"use client";

import { useState } from "react";
import { Plus, RotateCw, Trash2 } from "lucide-react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import type { RegistryPullSecret } from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import { formatDate } from "@/lib/format-time";
import {
  useDeleteRegistryCredential,
  useRegistryCredentials,
} from "@/lib/hooks/use-project-integrations";
import { confirmAction } from "@/providers/confirmation-provider";
import { CreateRegistryCredentialDialog } from "./create-registry-credential-dialog";
import { RotateRegistryCredentialDialog } from "./rotate-registry-credential-dialog";

export function RegistryCredentialsSection({
  projectId,
  canManage,
}: {
  projectId: string;
  canManage: boolean;
}) {
  const [createOpen, setCreateOpen] = useState(false);
  const [rotating, setRotating] = useState<RegistryPullSecret | null>(null);
  const query = useRegistryCredentials(projectId);
  const remove = useDeleteRegistryCredential(projectId);
  const credentials = query.data ?? [];

  const handleDelete = async (credential: RegistryPullSecret) => {
    if (!credential.id) return;
    const confirmed = await confirmAction({
      title: "Delete registry credential",
      description: `Delete the credential for ${credential.registry}? Private images there can no longer be pulled with it.`,
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    try {
      await remove.mutateAsync(credential.id);
      toast.success("Registry credential deleted");
    } catch (error) {
      toast.error(errorMessage(error, "Failed to delete registry credential"));
    }
  };

  return (
    <Card>
      <CardHeader className="flex flex-row items-center justify-between space-y-0">
        <CardTitle className="text-lg font-semibold">
          Registry Credentials
        </CardTitle>
        {canManage && (
          <Button size="sm" onClick={() => setCreateOpen(true)}>
            <Plus className="h-4 w-4" />
            Create Credential
          </Button>
        )}
      </CardHeader>
      <CardContent className="space-y-4">
        <QueryErrorNotice
          resource="registry credentials"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        {(!query.isError || query.data) && (
          <ResourceTable
            columns={["Registry", "Username", "Created"]}
            hasActions={canManage}
            isLoading={query.isLoading}
            isEmpty={credentials.length === 0}
            emptyMessage="No private registry credentials."
          >
            {credentials.map((credential) => (
              <TableRow key={credential.id ?? credential.registry}>
                <TableCell className="font-medium">
                  {credential.registry}
                </TableCell>
                <TableCell className="text-foreground/80">
                  {credential.username}
                </TableCell>
                <TableCell className="text-muted-foreground">
                  {credential.createdAt
                    ? formatDate(credential.createdAt)
                    : "—"}
                </TableCell>
                {canManage && (
                  <TableCell className="text-right">
                    <RowAction
                      icon={RotateCw}
                      label={`Rotate credential for ${credential.registry}`}
                      title="Rotate"
                      onClick={() => setRotating(credential)}
                    />
                    <RowAction
                      icon={Trash2}
                      label={`Delete credential for ${credential.registry}`}
                      title="Delete"
                      destructive
                      onClick={() => void handleDelete(credential)}
                      busy={
                        remove.isPending && remove.variables === credential.id
                      }
                    />
                  </TableCell>
                )}
              </TableRow>
            ))}
          </ResourceTable>
        )}
      </CardContent>

      {createOpen && (
        <CreateRegistryCredentialDialog
          projectId={projectId}
          onOpenChange={setCreateOpen}
        />
      )}
      {rotating?.id && (
        <RotateRegistryCredentialDialog
          key={rotating.id}
          projectId={projectId}
          credential={{ ...rotating, id: rotating.id }}
          onOpenChange={(open) => !open && setRotating(null)}
        />
      )}
    </Card>
  );
}
