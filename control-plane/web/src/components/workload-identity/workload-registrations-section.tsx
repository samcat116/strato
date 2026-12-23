"use client";

import { useState } from "react";
import { Plus, Trash2 } from "lucide-react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import type { WorkloadRegistration } from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import { formatDate } from "@/lib/format-time";
import {
  useDeleteWorkloadRegistration,
  useWorkloadRegistrations,
} from "@/lib/hooks/use-workload-registrations";
import { workloadRegistrationDeletionMessage } from "@/lib/workload-registration";
import { useOrganization } from "@/providers";
import { confirmAction } from "@/providers/confirmation-provider";
import { CreateWorkloadRegistrationDialog } from "./create-workload-registration-dialog";

const KIND_LABELS: Record<WorkloadRegistration["kind"], string> = {
  agent: "Agent",
  service_account: "Service account",
  workload: "Workload",
};

export function WorkloadRegistrationsSection() {
  const { currentOrg } = useOrganization();
  const [createOpen, setCreateOpen] = useState(false);
  const query = useWorkloadRegistrations();
  const remove = useDeleteWorkloadRegistration();
  const registrations = query.data ?? [];

  const handleDelete = async (registration: WorkloadRegistration) => {
    const confirmed = await confirmAction({
      title: "Delete workload identity",
      description: workloadRegistrationDeletionMessage(registration),
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    try {
      await remove.mutateAsync(registration.id);
      toast.success("Workload identity deleted");
    } catch (error) {
      toast.error(errorMessage(error, "Failed to delete workload identity"));
    }
  };

  return (
    <Card>
      <CardHeader className="flex flex-row items-center justify-between space-y-0">
        <CardTitle className="text-lg font-semibold">
          Workload Registry
        </CardTitle>
        {currentOrg && (
          <Button size="sm" onClick={() => setCreateOpen(true)}>
            <Plus className="h-4 w-4" />
            Create Registration
          </Button>
        )}
      </CardHeader>
      <CardContent className="space-y-4">
        <QueryErrorNotice
          resource="workload registrations"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        {(!query.isError || query.data) && (
          <ResourceTable
            columns={["Name", "SPIFFE ID", "Kind", "Created"]}
            isLoading={query.isLoading}
            isEmpty={registrations.length === 0}
            emptyMessage="No workload identities registered."
          >
            {registrations.map((registration) => (
              <TableRow key={registration.id}>
                <TableCell className="font-medium">
                  {registration.displayName ??
                    registration.agentName ??
                    "Unlabelled"}
                </TableCell>
                <TableCell
                  className="max-w-md truncate font-mono text-xs text-foreground/80"
                  title={registration.spiffeId}
                >
                  {registration.spiffeId}
                </TableCell>
                <TableCell className="text-foreground/80">
                  {KIND_LABELS[registration.kind] ?? registration.kind}
                </TableCell>
                <TableCell className="text-muted-foreground">
                  {registration.createdAt
                    ? formatDate(registration.createdAt)
                    : "—"}
                </TableCell>
                <TableCell className="text-right">
                  <RowAction
                    icon={Trash2}
                    label={`Delete registration ${registration.spiffeId}`}
                    title="Delete"
                    destructive
                    onClick={() => void handleDelete(registration)}
                    busy={
                      remove.isPending && remove.variables === registration.id
                    }
                  />
                </TableCell>
              </TableRow>
            ))}
          </ResourceTable>
        )}
      </CardContent>

      {createOpen && currentOrg && (
        <CreateWorkloadRegistrationDialog
          organizationId={currentOrg.id}
          organizationName={currentOrg.name}
          onOpenChange={setCreateOpen}
        />
      )}
    </Card>
  );
}
