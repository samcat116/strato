"use client";

import { useState } from "react";
import { Trash2 } from "lucide-react";

import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { StatusBadge } from "@/components/ui/status-badge";
import { TableCell, TableRow } from "@/components/ui/table";
import { agentsApi } from "@/lib/api/agents";
import { formatDateTime } from "@/lib/format-time";
import { useAgentEnrollments, useInvalidateAgents, usePermissions } from "@/lib/hooks";
import type { AgentEnrollmentListItem } from "@/types/api";
import { PageSection } from "./detail-rows";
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
    className: "bg-neutral/20 text-neutral border-neutral/30",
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
 * is also what someone who can't list them sees.
 */
export function AgentEnrollments({
  organizationId,
}: {
  organizationId: string;
}) {
  const query = useAgentEnrollments(organizationId);
  const invalidateAgents = useInvalidateAgents();
  const [revoking, setRevoking] = useState<AgentEnrollmentListItem | null>(null);
  const pending = (query.data ?? []).filter((enrollment) => !enrollment.isUsed);
  // Asked where each enrollment belongs: listing them is a permission of its own.
  const { permissions } = usePermissions(
    pending.flatMap(({ id, organizationId: orgId, organizationalUnitId: folderId }) => {
      const node = folderId
        ? { type: "organizational_unit" as const, id: folderId }
        : orgId && { type: "organization" as const, id: orgId };
      return node ? [{ key: id, action: "agent:manageEnrollments", node }] : [];
    })
  );

  if (pending.length === 0 && !query.error) return null;

  return (
    <PageSection
      title={`Pending Enrollments (${pending.length})`}
      info="Hosts with an install command that haven't registered yet. Revoke those you don't need, expired ones too."
    >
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
                {permissions[enrollment.id] && (
                  <RowAction
                    icon={Trash2}
                    destructive
                    label={`Revoke enrollment for ${enrollment.agentName}`}
                    title="Revoke enrollment"
                    onClick={() => setRevoking(enrollment)}
                  />
                )}
              </TableCell>
            </TableRow>
          ))}
        </ResourceTable>
      )}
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
    </PageSection>
  );
}
