"use client";

import { useState } from "react";
import { CircleCheck, TriangleAlert, Wrench, X } from "lucide-react";
import { toast } from "sonner";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import type {
  HierarchyRepairReport,
  HierarchyValidationReport,
} from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import {
  useHierarchyValidation,
  useRepairHierarchyIssues,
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
  over_depth: "Nested too deep",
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
  const repair = useRepairHierarchyIssues();
  const [selectedIds, setSelectedIds] = useState<string[]>([]);
  const [report, setReport] = useState<HierarchyRepairReport | null>(null);
  const issues = query.data?.issues ?? [];
  const repairable = issues.filter((issue) => issue.autoRepairable);
  // An issue that was fixed meanwhile is no longer there to repair.
  const selected = repairable.filter(({ id }) => selectedIds.includes(id));
  const allSelected = selected.length === repairable.length;

  const handleRepair = async () => {
    const names = selected.map(({ entityName }) => entityName).join(", ");
    const confirmed = await confirmAction({
      title: "Repair selected issues",
      description: `Rebuild the stored paths of ${names}? They stay where they are; only the paths are corrected.`,
      confirmLabel: "Repair",
    });
    if (!confirmed) return;
    try {
      setReport(await repair.mutateAsync(selected.map(({ id }) => id)));
      setSelectedIds([]);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to repair the hierarchy"));
    }
  };

  return (
    <Card>
      <CardHeader className="flex flex-row items-center justify-between space-y-0">
        <CardTitle className="text-lg font-semibold">
          Hierarchy Integrity
        </CardTitle>
        {repairable.length > 0 && (
          <div className="flex flex-wrap gap-2">
            <Button
              size="sm"
              variant="outline"
              disabled={repair.isPending}
              onClick={() =>
                setSelectedIds(allSelected ? [] : repairable.map(({ id }) => id))
              }
            >
              {allSelected ? "Clear Selection" : "Select All Repairable"}
            </Button>
            <Button
              size="sm"
              disabled={selected.length === 0 || repair.isPending}
              title={
                selected.length === 0 ? "Select the issues to repair" : undefined
              }
              onClick={() => void handleRepair()}
            >
              <Wrench className="h-4 w-4" />
              {repair.isPending
                ? "Repairing…"
                : `Repair Selected (${selected.length})`}
            </Button>
          </div>
        )}
      </CardHeader>
      <CardContent className="space-y-4">
        <QueryErrorNotice
          resource="hierarchy issues"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        {report && (
          <RepairReport report={report} onDismiss={() => setReport(null)} />
        )}
        {(!query.isError || query.data) && (
          <ResourceTable
            columns={[
              { label: "Select", hidden: true },
              "Name",
              "Issue",
              "Severity",
              "Details",
            ]}
            hasActions={false}
            isLoading={query.isLoading}
            isEmpty={issues.length === 0}
            emptyMessage="Hierarchy paths and parents are consistent."
          >
            {issues.map((issue) => (
              <TableRow key={issue.id}>
                <TableCell className="w-8">
                  <input
                    type="checkbox"
                    aria-label={`Select ${issue.entityName}`}
                    title={
                      issue.autoRepairable
                        ? undefined
                        : "Strato can't repair this by itself"
                    }
                    className="block size-4 accent-primary"
                    checked={selected.includes(issue)}
                    disabled={!issue.autoRepairable || repair.isPending}
                    onChange={(event) =>
                      setSelectedIds((ids) =>
                        event.target.checked
                          ? [...ids, issue.id]
                          : ids.filter((id) => id !== issue.id)
                      )
                    }
                  />
                </TableCell>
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
                  {!issue.autoRepairable && " This needs a fix by hand."}
                </TableCell>
              </TableRow>
            ))}
          </ResourceTable>
        )}
      </CardContent>
    </Card>
  );
}

/** What a repair changed, and what it left. */
function RepairReport({
  report,
  onDismiss,
}: {
  report: HierarchyRepairReport;
  onDismiss: () => void;
}) {
  const { success, repairedIssues, remainingIssues } = report;
  const Icon = success ? CircleCheck : TriangleAlert;

  return (
    <div
      role="status"
      className="flex items-start gap-3 rounded-md border border-border p-4 text-sm"
    >
      <Icon
        className={`mt-0.5 size-4 shrink-0 ${success ? "text-success" : "text-warning"}`}
      />
      <div className="min-w-0 flex-1 space-y-2">
        <p className="font-medium">{report.summary}</p>
        {repairedIssues.length > 0 && (
          <ul className="list-disc space-y-1 pl-4 break-words text-muted-foreground">
            {repairedIssues.map((issue) => (
              <li key={issue.issueId}>{issue.details}</li>
            ))}
          </ul>
        )}
        {remainingIssues.length > 0 && (
          <p className="text-muted-foreground">
            Still open:{" "}
            {remainingIssues
              .map(
                ({ entityName, type }) =>
                  `${entityName} (${(ISSUE_LABELS[type] ?? type).toLowerCase()})`
              )
              .join(", ")}
          </p>
        )}
      </div>
      <Button
        variant="ghost"
        size="icon"
        className="-my-2 -mr-2"
        aria-label="Dismiss the repair report"
        onClick={onDismiss}
      >
        <X className="size-4" />
      </Button>
    </div>
  );
}
