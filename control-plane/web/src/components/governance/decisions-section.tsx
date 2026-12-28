"use client";

import { useState } from "react";
import { Button } from "@/components/ui/button";
import { Badge } from "@/components/ui/badge";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import { formatDateTime } from "@/lib/format-time";
import { useUsers } from "@/lib/hooks";
import { useDecisionLogs } from "@/lib/hooks/use-governance";

const DECISIONS: Record<string, { label: string; className: string }> = {
  allow: { label: "Allowed", className: "bg-success/10 text-success" },
  deny: { label: "Denied", className: "bg-destructive/10 text-destructive" },
  credential_restricted: {
    label: "Credential restricted",
    className: "bg-warning/10 text-warning",
  },
};

export function DecisionsSection() {
  const [cursors, setCursors] = useState<string[]>([]);
  const query = useDecisionLogs(100, cursors.at(-1));
  const cursor = query.data?.at(-1)?.nextCursor;
  const { data: users = [] } = useUsers();
  const decisions = query.data ?? [];
  // Users are logged by bare ID; anything else carries its type as a prefix.
  const subjectName = (subject: string) => {
    const user = users.find(
      ({ id }) => id.toLowerCase() === subject.toLowerCase()
    );
    return user && (user.displayName || user.username);
  };

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-lg font-semibold">
          Recent Authorization Decisions
        </CardTitle>
        <p className="text-sm text-muted-foreground">
          Page {cursors.length + 1} · Up to 100 decisions per page
        </p>
      </CardHeader>
      <CardContent className="space-y-4">
        <QueryErrorNotice
          resource="authorization decisions"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        {(!query.isError || query.data) && (
          <ResourceTable
            columns={["Time", "Decision", "Action", "Subject", "Tier"]}
            hasActions={false}
            isLoading={query.isLoading}
            isEmpty={decisions.length === 0}
            emptyMessage="No authorization decisions recorded yet."
          >
            {decisions.map((entry) => {
              const decision = DECISIONS[entry.decision];
              const name = subjectName(entry.subject);
              return (
                <TableRow key={entry.id}>
                  <TableCell className="text-muted-foreground">
                    {entry.createdAt ? formatDateTime(entry.createdAt) : "—"}
                  </TableCell>
                  <TableCell>
                    <Badge
                      className={`border-transparent ${decision?.className ?? "bg-muted text-foreground/80"}`}
                    >
                      {decision?.label ?? entry.decision}
                    </Badge>
                  </TableCell>
                  <TableCell className="font-mono text-foreground/80">
                    {entry.action ?? "—"}
                  </TableCell>
                  <TableCell title={entry.subject}>
                    {name ?? (
                      <span className="font-mono text-xs">{entry.subject}</span>
                    )}
                  </TableCell>
                  <TableCell className="text-foreground/80">
                    {entry.tier ?? "—"}
                  </TableCell>
                </TableRow>
              );
            })}
          </ResourceTable>
        )}
        <div className="flex justify-end gap-2">
          <Button
            variant="outline"
            disabled={!cursors.length}
            onClick={() => setCursors(cursors.slice(0, -1))}
          >
            Newer
          </Button>
          <Button
            variant="outline"
            disabled={!cursor || cursors.includes(cursor)}
            onClick={() => cursor && setCursors([...cursors, cursor])}
          >
            Older
          </Button>
        </div>
      </CardContent>
    </Card>
  );
}
