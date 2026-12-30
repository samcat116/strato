"use client";

import { useState } from "react";
import { Fingerprint, Pencil, Plus, ShieldPlus, Trash2 } from "lucide-react";
import { useRouter } from "next/navigation";
import { toast } from "sonner";
import { PoliciesAction } from "@/components/policies";
import { INSTALLATION } from "@/components/policies/policy-model";
import { Badge } from "@/components/ui/badge";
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
import { useAuth } from "@/providers";
import { confirmAction } from "@/providers/confirmation-provider";
import { CreateServiceAccountDialog } from "./create-service-account-dialog";
import { EditServiceAccountDialog } from "./edit-service-account-dialog";
import { ServiceAccountIdentitiesDialog } from "./service-account-identities-dialog";

const NO_ACCOUNTS: ServiceAccount[] = [];

export function ServiceAccountsSection({
  projectId,
  canCreate,
  canManageIdentities,
}: {
  projectId: string;
  canCreate: boolean;
  /** Whether the user may change the accounts' identities. */
  canManageIdentities: boolean;
}) {
  const router = useRouter();
  const { user } = useAuth();
  // Only a system admin may touch an account that is one.
  const isOpen = (account: ServiceAccount) => !account.isSystemAdmin || !!user?.isSystemAdmin;
  const [createOpen, setCreateOpen] = useState(false);
  const [openAccountId, setOpenAccountId] = useState("");
  const [editing, setEditing] = useState<ServiceAccount | null>(null);
  const query = useServiceAccounts(projectId);
  const remove = useDeleteServiceAccount();
  const { matching: accounts, bar: filterBar } = useMetadataFilters(query.data ?? NO_ACCOUNTS);
  const selection = useLabelSelection(accounts, metadataTargets.serviceAccount);
  const openAccount = selectedServiceAccountForProject(
    query.data,
    openAccountId,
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
      description: `Delete "${account.name}" and all its identities? Workloads and CI jobs that use it lose access immediately.`,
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
            columns={["Name", "Description"]}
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
                  {account.isSystemAdmin && (
                    <Badge className="ml-2 bg-highlight/20 text-highlight border-transparent">
                      System Admin
                    </Badge>
                  )}
                  <LabelBadges labels={account.labels} />
                </TableCell>
                <TableCell className="max-w-md whitespace-normal text-muted-foreground">
                  {account.description || "—"}
                </TableCell>
                <TableCell className="text-right">
                    <div className="flex items-center justify-end gap-1">
                      <MetadataRowAction target={metadataTargets.serviceAccount(account)} />
                      <PoliciesAction
                        type="service_account"
                        id={account.id}
                        name={account.name}
                      />
                      {user?.isSystemAdmin && !account.isSystemAdmin && (
                        <RowAction
                          icon={ShieldPlus}
                          label={`Make ${account.name} system admin`}
                          title="Make system admin"
                          onClick={() =>
                            router.push(
                              `/access/policies/new?where=${INSTALLATION.type}/${INSTALLATION.id}&who=service_account/${account.id}`
                            )
                          }
                        />
                      )}
                      {canManageIdentities && isOpen(account) && (
                        <RowAction
                          icon={Fingerprint}
                          label={`Identities of ${account.name}`}
                          title="Identities"
                          onClick={() => setOpenAccountId(account.id)}
                        />
                      )}
                      {permissions[`update:${account.id}`] && isOpen(account) && (
                        <RowAction
                          icon={Pencil}
                          label={`Edit ${account.name}`}
                          title="Edit description"
                          onClick={() => setEditing(account)}
                        />
                      )}
                      {permissions[`delete:${account.id}`] && isOpen(account) && (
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
      {openAccount && (
        <ServiceAccountIdentitiesDialog
          key={openAccount.id}
          account={openAccount}
          canManage={canManageIdentities}
          onOpenChange={(open) => !open && setOpenAccountId("")}
        />
      )}
    </Card>
  );
}
