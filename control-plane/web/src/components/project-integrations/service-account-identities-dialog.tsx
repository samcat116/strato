"use client";

import { useState, type FormEvent } from "react";
import { Loader2, Plus, Trash2 } from "lucide-react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import type {
  ServiceAccount,
  WorkloadRegistration,
} from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import {
  useCreateServiceAccountRegistration,
  useDeleteServiceAccountRegistration,
  useServiceAccountRegistrations,
} from "@/lib/hooks/use-project-integrations";
import { confirmAction } from "@/providers/confirmation-provider";
import { ServiceAccountBuckets } from "./service-account-buckets";
import { ServiceAccountOIDCTrusts } from "./service-account-oidc-trusts";

/** Which SPIFFE IDs may act as a service account. */
export function ServiceAccountIdentitiesDialog({
  account,
  canManage,
  onOpenChange,
}: {
  account: ServiceAccount;
  canManage: boolean;
  onOpenChange: (open: boolean) => void;
}) {
  return (
    <Dialog open onOpenChange={onOpenChange}>
      <DialogContent size="xl" className="max-h-[90vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle info="SPIFFE registrations and outside OIDC trusts let workloads act as this service account. Its policies decide what they can do.">
            Identities of {account.name}
          </DialogTitle>
          <DialogDescription>Manage the identities that can act as this service account.</DialogDescription>
        </DialogHeader>
        <Registrations accountId={account.id} canManage={canManage} />
        <ServiceAccountBuckets account={account} canManage={canManage} />
        <ServiceAccountOIDCTrusts accountId={account.id} canManage={canManage} />
      </DialogContent>
    </Dialog>
  );
}

function Registrations({ accountId, canManage }: { accountId: string; canManage: boolean }) {
  const [spiffeId, setSpiffeId] = useState("");
  const query = useServiceAccountRegistrations(accountId);
  const create = useCreateServiceAccountRegistration(accountId);
  const remove = useDeleteServiceAccountRegistration(accountId);
  const registrations = query.data ?? [];

  const handleAdd = async (event: FormEvent) => {
    event.preventDefault();
    try {
      await create.mutateAsync(spiffeId.trim());
      setSpiffeId("");
      toast.success("SPIFFE ID registered");
    } catch (error) {
      toast.error(errorMessage(error, "Failed to register SPIFFE ID"));
    }
  };

  const handleRemove = async (registration: WorkloadRegistration) => {
    const confirmed = await confirmAction({
      title: "Remove SPIFFE ID",
      description: `Remove ${registration.spiffeId}? Workloads that present it can no longer use this service account.`,
      confirmLabel: "Remove",
    });
    if (!confirmed) return;
    try {
      await remove.mutateAsync(registration.id);
      toast.success("SPIFFE ID removed");
    } catch (error) {
      toast.error(errorMessage(error, "Failed to remove SPIFFE ID"));
    }
  };

  return (
    <div className="space-y-4">
      <h3 className="font-medium">SPIFFE IDs</h3>
      {canManage && <form onSubmit={handleAdd}>
        <fieldset
          disabled={create.isPending}
          className="flex min-w-0 items-end gap-2"
        >
          <Field
            id="service-account-spiffe"
            label="SPIFFE ID"
            className="min-w-0 flex-1"
          >
            <Input
              id="service-account-spiffe"
              value={spiffeId}
              onChange={(event) => setSpiffeId(event.target.value)}
              placeholder="spiffe://example.org/workload/api"
              className="font-mono"
              required
            />
          </Field>
          <Button type="submit" variant="outline">
            {create.isPending ? (
              <Loader2 className="h-4 w-4 animate-spin" />
            ) : (
              <Plus className="h-4 w-4" />
            )}
            Register
          </Button>
        </fieldset>
      </form>}
      <QueryErrorNotice
        resource="SPIFFE IDs"
        error={query.error}
        hasData={query.data !== undefined}
        onRetry={() => void query.refetch()}
      />
      {(!query.isError || query.data) && (
        <ResourceTable
          columns={["SPIFFE ID"]}
          hasActions={canManage}
          isLoading={query.isLoading}
          isEmpty={registrations.length === 0}
          emptyMessage="No SPIFFE IDs registered."
        >
          {registrations.map((registration) => (
            <TableRow key={registration.id}>
              <TableCell className="font-mono text-sm break-all whitespace-normal">
                {registration.spiffeId}
              </TableCell>
              {canManage && <TableCell className="text-right">
                <RowAction
                  icon={Trash2}
                  label={`Remove ${registration.spiffeId}`}
                  title="Remove"
                  destructive
                  onClick={() => void handleRemove(registration)}
                  busy={
                    remove.isPending && remove.variables === registration.id
                  }
                />
              </TableCell>}
            </TableRow>
          ))}
        </ResourceTable>
      )}
    </div>
  );
}
