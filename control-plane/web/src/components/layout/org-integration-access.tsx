"use client";

import type { ReactNode } from "react";

import { PageLoading } from "@/components/ui/page-states";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { usePermissions } from "@/lib/hooks";

/**
 * Gates an organization integration on its own `<service>:read` and
 * `<service>:manage` actions, which are separate from managing the
 * organization. Children render only for someone who can read, and are told
 * whether they can also manage.
 */
export function OrgIntegrationAccess({
  orgId,
  service,
  resource,
  children,
}: {
  orgId: string;
  service: "webhook" | "ssf" | "scim";
  /** What the reader sees, as in "You don't have permission to view webhooks." */
  resource: string;
  children: (access: { canManage: boolean }) => ReactNode;
}) {
  const node = { type: "organization" as const, id: orgId };
  const { permissions, isLoading, error, refetch } = usePermissions([
    { key: "read", action: `${service}:read`, node },
    { key: "manage", action: `${service}:manage`, node },
  ]);

  if (isLoading) return <PageLoading />;
  if (error) {
    return (
      <QueryErrorNotice
        resource={`access to ${resource}`}
        error={error}
        hasData={false}
        onRetry={() => void refetch()}
      />
    );
  }
  if (!permissions.read) {
    return (
      <p className="py-8 text-center text-muted-foreground">
        You don&apos;t have permission to view {resource}. The organization
        admin role includes it.
      </p>
    );
  }
  return children({ canManage: permissions.manage });
}
