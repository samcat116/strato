"use client";

import { Wrench } from "lucide-react";
import { toast } from "sonner";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import type { HierarchyValidationReport } from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import {
  useHierarchyValidation,
  useRebuildHierarchyPaths,
} from "@/lib/hooks/use-governance";
import { confirmAction } from "@/providers/confirmation-provider";

type HierarchyIssue = HierarchyValidationReport["issues"][number];

const ENTITY_LABELS: Record<HierarchyIssue["entityType"], string> = {
  ou: "Folder",
  project: "Project",
  vm: "Virtual machine",
  quota: "Quota",
};

const ISSUE_LABELS: Record<HierarchyIssue["type"], string> = {
  circular_reference: "Circular reference",
  broken_path: "Drifted path",
  orphaned_resource: "Missing parent",
  quota_violation: "Quota violation",
};

const SEVERITIES: Record<
  HierarchyIssue["severity"],
  { label: string; className: string }
> = {
  critical: {
    label: "Critical",
    className: "bg-destructive/10 text-destructive",
  },
  warning: { label: "Warning", className: "bg-warning/10 text-warning" },
  info: { label: "Info", className: "bg-info/10 text-info" },
};

export function HierarchyIntegritySection() {
  const query = useHierarchyValidation();
  const rebuild = useRebuildHierarchyPaths();
  const issues = query.data?.issues ?? [];
  const drifted = issues.filter((issue) => issue.type === "broken_path").length;

  const handleRebuild = async () => {
    const confirmed = await confirmAction({
      title: "Rebuild drifted paths",
      description:
        "Rebuild every drifted path now? Folders and projects stay where they are; only their stored paths are corrected.",
      confirmLabel: "Rebuild",
    });
    if (!confirmed) return;
    try {
      await rebuild.mutateAsync(undefined);
      toast.success("Drifted paths rebuilt");
    } catch (error) {
      toast.error(errorMessage(error, "Failed to rebuild paths"));
    }
  };

  return (
    <Card>
      <CardHeader className="flex flex-row items-center justify-between space-y-0">
        <CardTitle className="text-lg font-semibold">
          Hierarchy Integrity
        </CardTitle>
        <Button
          size="sm"
          variant="outline"
          disabled={drifted === 0 || rebuild.isPending}
          title={drifted === 0 ? "No path has drifted" : undefined}
          onClick={() => void handleRebuild()}
        >
          <Wrench className="h-4 w-4" />
          Rebuild Drifted Paths
        </Button>
      </CardHeader>
      <CardContent className="space-y-4">
        <QueryErrorNotice
          resource="hierarchy issues"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        {(!query.isError || query.data) && (
          <ResourceTable
            columns={["Name", "Issue", "Severity", "Details"]}
            hasActions={false}
            isLoading={query.isLoading}
            isEmpty={issues.length === 0}
            emptyMessage="Hierarchy paths and parents are consistent."
          >
            {issues.map((issue) => (
              <TableRow key={issue.id}>
                <TableCell>
                  <div className="font-medium">{issue.entityName}</div>
                  <div className="text-xs text-muted-foreground">
                    {ENTITY_LABELS[issue.entityType] ?? issue.entityType}
                  </div>
                </TableCell>
                <TableCell className="text-foreground/80">
                  {ISSUE_LABELS[issue.type] ?? issue.type}
                </TableCell>
                <TableCell>
                  <Badge
                    className={`border-transparent ${SEVERITIES[issue.severity]?.className ?? ""}`}
                  >
                    {SEVERITIES[issue.severity]?.label ?? issue.severity}
                  </Badge>
                </TableCell>
                <TableCell className="whitespace-normal text-muted-foreground">
                  {issue.description}
                </TableCell>
              </TableRow>
            ))}
          </ResourceTable>
        )}
      </CardContent>
    </Card>
  );
}
