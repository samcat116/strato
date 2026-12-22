"use client";

import type { ReactNode } from "react";

import { PageHeader, PageShell } from "@/components/ui/page-header";
import { NoOrganizationSelected, PageLoading } from "@/components/ui/page-states";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { useCurrentOrgAccess } from "@/lib/hooks/use-current-org-access";

/**
 * A page about the current organization. Resolves the organization and whether
 * the viewer can manage it, then hands both to `children`.
 */
export function OrgAccessPage({
  title,
  description,
  children,
}: {
  title: string;
  description: ReactNode;
  children: (access: { orgId: string; canManage: boolean }) => ReactNode;
}) {
  const { orgId, canManage, isLoading, error, retry } = useCurrentOrgAccess();

  if (isLoading) return <PageLoading />;
  if (!orgId && !error) return <NoOrganizationSelected />;

  return (
    <PageShell>
      <PageHeader title={title} description={description} />
      <QueryErrorNotice
        resource="organization access"
        error={error}
        hasData={!!orgId}
        onRetry={() => void retry()}
      />
      {orgId && children({ orgId, canManage })}
    </PageShell>
  );
}
