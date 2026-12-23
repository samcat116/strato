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
import { NativeSelect } from "@/components/ui/native-select";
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
  useSetServiceAccountRole,
  type ServiceAccountRole,
} from "@/lib/hooks/use-project-integrations";
import { confirmAction } from "@/providers/confirmation-provider";

const ROLES: { value: ServiceAccountRole; label: string }[] = [
  { value: "viewer", label: "Viewer" },
  { value: "operator", label: "Operator" },
  { value: "editor", label: "Editor" },
  { value: "admin", label: "Admin" },
];

/** What a service account may do, and which SPIFFE IDs may act as it. */
export function ServiceAccountAccessDialog({
  account,
  onOpenChange,
}: {
  account: ServiceAccount;
  onOpenChange: (open: boolean) => void;
}) {
  return (
    <Dialog open onOpenChange={onOpenChange}>
      <DialogContent size="lg">
        <DialogHeader>
          <DialogTitle>Access for {account.name}</DialogTitle>
          <DialogDescription>
            The account&apos;s role on this project, and the SPIFFE IDs of the
            workloads that can use it.
          </DialogDescription>
        </DialogHeader>
        <RoleForm key={account.projectRoles.join()} account={account} />
        <Registrations accountId={account.id} />
      </DialogContent>
    </Dialog>
  );
}

function RoleForm({ account }: { account: ServiceAccount }) {
  const current = account.projectRoles[0] ?? "";
  const [role, setRole] = useState<ServiceAccountRole | "">(current);
  const save = useSetServiceAccountRole(account.id);

  const handleSubmit = async (event: FormEvent) => {
    event.preventDefault();
    try {
      await save.mutateAsync(role || null);
      toast.success(role ? "Project role set" : "Project role cleared");
    } catch (error) {
      toast.error(errorMessage(error, "Failed to change the project role"));
    }
  };

  return (
    <form onSubmit={handleSubmit}>
      <fieldset
        disabled={save.isPending}
        className="flex min-w-0 items-end gap-2"
      >
        <Field
          id="service-account-role"
          label="Project role"
          className="min-w-0 flex-1"
        >
          <NativeSelect
            id="service-account-role"
            value={role}
            onChange={(event) =>
              setRole(event.target.value as ServiceAccountRole | "")
            }
          >
            <option value="">No role</option>
            {ROLES.map(({ value, label }) => (
              <option key={value} value={value}>
                {label}
              </option>
            ))}
          </NativeSelect>
        </Field>
        <Button
          type="submit"
          variant="outline"
          // An account with several roles can always be reduced to one.
          disabled={role === current && account.projectRoles.length < 2}
        >
          {save.isPending && <Loader2 className="h-4 w-4 animate-spin" />}
          Save Role
        </Button>
      </fieldset>
    </form>
  );
}

function Registrations({ accountId }: { accountId: string }) {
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
    <div className="space-y-4 border-t border-border pt-4">
      <form onSubmit={handleAdd}>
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
      </form>
      <QueryErrorNotice
        resource="SPIFFE IDs"
        error={query.error}
        hasData={query.data !== undefined}
        onRetry={() => void query.refetch()}
      />
      {(!query.isError || query.data) && (
        <ResourceTable
          columns={["SPIFFE ID"]}
          isLoading={query.isLoading}
          isEmpty={registrations.length === 0}
          emptyMessage="No SPIFFE IDs yet, so nothing can use this account."
        >
          {registrations.map((registration) => (
            <TableRow key={registration.id}>
              <TableCell className="font-mono text-sm break-all whitespace-normal">
                {registration.spiffeId}
              </TableCell>
              <TableCell className="text-right">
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
              </TableCell>
            </TableRow>
          ))}
        </ResourceTable>
      )}
    </div>
  );
}
