"use client";

import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import {
  StatusBadge,
  type StatusBadgeConfig,
} from "@/components/ui/status-badge";
import { TableCell, TableRow } from "@/components/ui/table";
import { formatDateTime } from "@/lib/format-time";
import { useOperationHistory } from "@/lib/hooks/use-operation-history";
import { operationLabel } from "@/lib/operation-labels";
import type { Operation } from "@/types/api";

const statusConfig: Record<Operation["status"], StatusBadgeConfig> = {
  pending: {
    label: "In progress",
    className: "bg-info/20 text-info border-info/30 animate-pulse",
  },
  succeeded: {
    label: "Succeeded",
    className: "bg-success/20 text-success border-success/30",
  },
  failed: {
    label: "Failed",
    className: "bg-destructive/20 text-destructive border-destructive/30",
  },
};

/** What was done to a VM or sandbox, and how each request ended. */
export function OperationHistoryCard({
  kind,
  resourceId,
}: {
  kind: "vms" | "sandboxes";
  resourceId: string;
}) {
  const query = useOperationHistory(kind, resourceId);
  const { data: operations = [], isLoading } = query;

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-lg font-semibold">Activity</CardTitle>
        <CardDescription>
          The most recent operations and how they ended.
        </CardDescription>
      </CardHeader>
      <CardContent>
        <QueryErrorNotice
          resource="activity"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        <ResourceTable
          columns={["Operation", "Status", "Started", "Finished"]}
          hasActions={false}
          isLoading={isLoading}
          isEmpty={operations.length === 0}
          emptyMessage="No activity recorded yet."
        >
          {operations.map((operation) => (
            <TableRow key={operation.id}>
              <TableCell>
                <p className="font-medium">{operationLabel(operation.kind)}</p>
                {operation.error && (
                  <p className="max-w-xl text-xs break-words whitespace-normal text-destructive">
                    {operation.error}
                  </p>
                )}
              </TableCell>
              <TableCell>
                <StatusBadge status={operation.status} config={statusConfig} />
              </TableCell>
              <TableCell className="text-foreground/80">
                {operation.createdAt ? formatDateTime(operation.createdAt) : "—"}
              </TableCell>
              <TableCell className="text-foreground/80">
                {operation.completedAt
                  ? formatDateTime(operation.completedAt)
                  : "—"}
              </TableCell>
            </TableRow>
          ))}
        </ResourceTable>
      </CardContent>
    </Card>
  );
}
