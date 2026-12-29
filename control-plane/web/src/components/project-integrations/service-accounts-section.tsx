"use client";

import { useState } from "react";
import { KeyRound, Pencil, Plus, Trash2 } from "lucide-react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  LabelBadges,
  MetadataRowAction,
  metadataTargets,
  useLabelSelection,
} from "@/components/metadata";
import { MetadataFilterBar } from "@/components/metadata/metadata-filter-bar";
import { useMetadataFilters } from "@/components/ui/resource-list-controls";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import type { ServiceAccount } from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import { usePermissions } from "@/lib/hooks";
import {
  useDeleteServiceAccount,
  useServiceAccounts,
} from "@/lib/hooks/use-project-integrations";
import { selectedServiceAccountForProject } from "@/lib/service-account-selection";
import { confirmAction } from "@/providers/confirmation-provider";
import { CreateServiceAccountDialog } from "./create-service-account-dialog";
import { EditServiceAccountDialog } from "./edit-service-account-dialog";
import { ServiceAccountAccessDialog } from "./service-account-access-dialog";

const NO_ACCOUNTS: ServiceAccount[] = [];

export function ServiceAccountsSection({
  projectId,
  canCreate,
  canManageAccess,
}: {
  projectId: string;
  canCreate: boolean;
  /** Whether the user may change the accounts' roles and SPIFFE IDs. */
  canManageAccess: boolean;
}) {
  const [createOpen, setCreateOpen] = useState(false);
  const [accessAccountId, setAccessAccountId] = useState("");
  const [editing, setEditing] = useState<ServiceAccount | null>(null);
  const query = useServiceAccounts(projectId);
  const remove = useDeleteServiceAccount();
  const { matching: accounts, bar: filterBar } = useMetadataFilters(query.data ?? NO_ACCOUNTS);
  const selection = useLabelSelection(accounts, metadataTargets.serviceAccount);
  // Read from the list, so the dialog shows a role change as soon as it lands.
  const accessAccount = selectedServiceAccountForProject(
    query.data,
    accessAccountId,
    projectId
  );
  const { permissions } = usePermissions(
    accounts.flatMap((account) =>
      (["update", "delete"] as const).map((verb) => ({
        key: `${verb}:${account.id}`,
        action: `serviceaccount:${verb}`,
        node: { type: "service_account" as const, id: account.id },
      }))
    )
  );
  const handleDelete = async (account: ServiceAccount) => {
    const confirmed = await confirmAction({
      title: "Delete service account",
      description: `Delete "${account.name}" and all its SPIFFE IDs? Workloads that use it lose access immediately.`,
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    try {
      await remove.mutateAsync(account.id);
      toast.success(`Service account "${account.name}" deleted`);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to delete service account"));
    }
  };

  return (
    <Card>
      <CardHeader className="flex flex-row items-center justify-between space-y-0">
        <CardTitle className="text-lg font-semibold">
          Service Accounts
        </CardTitle>
        {canCreate && (
          <Button size="sm" onClick={() => setCreateOpen(true)}>
            <Plus className="h-4 w-4" />
            Create Service Account
          </Button>
        )}
      </CardHeader>
      <CardContent className="space-y-4">
        <QueryErrorNotice
          resource="service accounts"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        <MetadataFilterBar {...filterBar} />
        {(!query.isError || query.data) && (
          <ResourceTable
            selection={selection.table}
            columns={["Name", "Description", "Project Role"]}
            isLoading={query.isLoading}
            isEmpty={accounts.length === 0}
            emptyMessage={
              filterBar.filters.length > 0
                ? "No service accounts match the filters."
                : "No service accounts."
            }
          >
            {accounts.map((account) => (
              <TableRow key={account.id}>
                {selection.cell(account)}
                <TableCell className="font-medium">
                  {account.name}
                  <LabelBadges labels={account.labels} />
                </TableCell>
                <TableCell className="max-w-md whitespace-normal text-muted-foreground">
                  {account.description || "—"}
                </TableCell>
                <TableCell className="text-foreground/80 capitalize">
                  {account.projectRoles.join(", ") || "None"}
                </TableCell>
                <TableCell className="text-right">
                    <div className="flex items-center justify-end gap-1">
                      <MetadataRowAction target={metadataTargets.serviceAccount(account)} />
                      {canManageAccess && (
                        <RowAction
                          icon={KeyRound}
                          label={`Manage access for ${account.name}`}
                          title="Manage role and SPIFFE IDs"
                          onClick={() => setAccessAccountId(account.id)}
                        />
                      )}
                      {permissions[`update:${account.id}`] && (
                        <RowAction
                          icon={Pencil}
                          label={`Edit ${account.name}`}
                          title="Edit description"
                          onClick={() => setEditing(account)}
                        />
                      )}
                      {permissions[`delete:${account.id}`] && (
                        <RowAction
                          icon={Trash2}
                          label={`Delete ${account.name}`}
                          title="Delete"
                          destructive
                          onClick={() => void handleDelete(account)}
                          busy={
                            remove.isPending && remove.variables === account.id
                          }
                        />
                      )}
                    </div>
                </TableCell>
              </TableRow>
            ))}
          </ResourceTable>
        )}
      </CardContent>

      {createOpen && (
        <CreateServiceAccountDialog
          projectId={projectId}
          onOpenChange={setCreateOpen}
        />
      )}
      {editing && (
        <EditServiceAccountDialog
          key={editing.id}
          account={editing}
          onOpenChange={(open) => !open && setEditing(null)}
        />
      )}
      {accessAccount && canManageAccess && (
        <ServiceAccountAccessDialog
          key={accessAccount.id}
          account={accessAccount}
          onOpenChange={(open) => !open && setAccessAccountId("")}
        />
      )}
    </Card>
  );
}
