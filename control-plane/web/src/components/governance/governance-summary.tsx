"use client";

import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  useDecisionSummary,
  useHierarchyValidation,
  usePolicySetVersion,
} from "@/lib/hooks/use-governance";

function SummaryCard({
  title,
  value,
  detail,
}: {
  title: string;
  value: number | undefined;
  detail: string;
}) {
  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-sm">{title}</CardTitle>
      </CardHeader>
      <CardContent>
        <p className="text-2xl font-semibold">{value ?? "—"}</p>
        <p className="text-sm text-muted-foreground">{detail}</p>
      </CardContent>
    </Card>
  );
}

export function GovernanceSummary() {
  const version = usePolicySetVersion();
  const decisions = useDecisionSummary(24);
  // The hierarchy section reports this query's own failure.
  const hierarchy = useHierarchyValidation();

  return (
    <>
      <QueryErrorNotice
        resource="governance telemetry"
        error={version.error ?? decisions.error}
        hasData={version.data !== undefined || decisions.data !== undefined}
        onRetry={() => {
          void version.refetch();
          void decisions.refetch();
        }}
      />
      <div className="grid gap-4 md:grid-cols-3">
        <SummaryCard
          title="Policy Version"
          value={version.data?.version}
          detail={`Replica ${version.data?.replicaVersion ?? "—"}`}
        />
        <SummaryCard
          title="Hierarchy Issues"
          value={hierarchy.data?.summary.totalIssues}
          detail={`${hierarchy.data?.summary.criticalIssues ?? 0} critical`}
        />
        <SummaryCard
          title="Decisions in Top Buckets"
          value={decisions.data?.reduce((sum, { count }) => sum + count, 0)}
          detail="Last 24 hours"
        />
      </div>
    </>
  );
}
