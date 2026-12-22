"use client";

import { useState } from "react";
import { Trash2 } from "lucide-react";

import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { StatusBadge } from "@/components/ui/status-badge";
import { TableCell, TableRow } from "@/components/ui/table";
import { agentsApi } from "@/lib/api/agents";
import { formatDateTime } from "@/lib/format-time";
import { useAgentEnrollments, useInvalidateAgents } from "@/lib/hooks";
import type { AgentEnrollmentListItem } from "@/types/api";
import { RevokeIdentityDialog } from "./revoke-identity-dialog";

const statusConfig = {
  waiting: {
    label: "Waiting for host",
    className: "bg-info/20 text-info border-info/30",
  },
  installing: {
    label: "Installing",
    className: "bg-info/20 text-info border-info/30",
  },
  expired: {
    label: "Expired",
    className: "bg-gray-500/20 text-muted-foreground border-gray-500/30",
  },
};

/**
 * An enrollment stops being valid when a host redeems its token, which is
 * before the agent registers. Only one past its expiry can no longer be used.
 */
function enrollmentStatus(
  enrollment: AgentEnrollmentListItem,
  now: number
): keyof typeof statusConfig {
  if (enrollment.isValid) return "waiting";
  return Date.parse(enrollment.expiresAt) > now ? "installing" : "expired";
}

/**
 * Enrollments no host has used yet. Renders nothing when there are none, which
 * is also what someone who can't manage agents sees.
 */
export function AgentEnrollmentsCard({
  organizationId,
}: {
  organizationId: string;
}) {
  const query = useAgentEnrollments(organizationId);
  const invalidateAgents = useInvalidateAgents();
  const [revoking, setRevoking] = useState<AgentEnrollmentListItem | null>(null);
  const pending = (query.data ?? []).filter((enrollment) => !enrollment.isUsed);

  if (pending.length === 0 && !query.error) return null;

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-lg font-semibold">
          Pending Enrollments ({pending.length})
        </CardTitle>
        <CardDescription>
          Hosts that were given an install command and haven&apos;t registered
          yet. Revoke one you no longer need, even after it expires.
        </CardDescription>
      </CardHeader>
      <CardContent>
        <QueryErrorNotice
          resource="pending enrollments"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        {pending.length > 0 && (
          <ResourceTable
            columns={["Agent", "Status", "Created", "Expires"]}
            isLoading={false}
            isEmpty={false}
            emptyMessage={null}
          >
            {pending.map((enrollment) => (
              <TableRow key={enrollment.id}>
                <TableCell className="font-medium">
                  {enrollment.agentName}
                </TableCell>
                <TableCell>
                  <StatusBadge
                    status={enrollmentStatus(enrollment, query.dataUpdatedAt)}
                    config={statusConfig}
                  />
                </TableCell>
                <TableCell className="text-foreground/80">
                  {enrollment.createdAt
                    ? formatDateTime(enrollment.createdAt)
                    : "—"}
                </TableCell>
                <TableCell className="text-foreground/80">
                  {formatDateTime(enrollment.expiresAt)}
                </TableCell>
                <TableCell className="text-right">
                  <RowAction
                    icon={Trash2}
                    destructive
                    label={`Revoke enrollment for ${enrollment.agentName}`}
                    title="Revoke enrollment"
                    onClick={() => setRevoking(enrollment)}
                  />
                </TableCell>
              </TableRow>
            ))}
          </ResourceTable>
        )}
      </CardContent>
      {revoking && (
        <RevokeIdentityDialog
          title={`Revoke enrollment for ${revoking.agentName}?`}
          description="The install command stops working, and the name can be enrolled again."
          submitLabel="Revoke Enrollment"
          successMessage="Enrollment revoked"
          errorFallback="Failed to revoke enrollment"
          onRevoke={async (skip) => {
            await agentsApi.revokeEnrollment(revoking.id, skip);
            invalidateAgents();
          }}
          onClose={() => setRevoking(null)}
        />
      )}
    </Card>
  );
}
