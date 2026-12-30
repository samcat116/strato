"use client";

import { redirect } from "next/navigation";
import { useState } from "react";

import { AuditLogCard } from "@/components/audit/audit-log-card";
import { NativeSelect } from "@/components/ui/native-select";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { PageLoading } from "@/components/ui/page-states";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { useAllOrganizations } from "@/lib/hooks/use-all-organizations";
import { useAuth } from "@/providers";

/** The trail of the whole installation, which can be narrowed to one organization. */
export default function InstallationAuditLogPage() {
  const { user, isLoading } = useAuth();

  if (isLoading) return <PageLoading />;
  // Whoever can't read this log may still be able to read their organization's.
  if (!user?.isSystemAdmin) redirect("/access/audit");
  return <InstallationAudit />;
}

function InstallationAudit() {
  const query = useAllOrganizations();
  const [organizationId, setOrganizationId] = useState("");

  return (
    <PageShell>
      <PageHeader
        title="Audit Log"
        description="All activity on this Strato installation"
        actions={
          <NativeSelect
            aria-label="Organization"
            className="w-56"
            value={organizationId}
            onChange={(event) => setOrganizationId(event.target.value)}
          >
            <option value="">All organizations</option>
            {query.data?.map(({ id, name }) => (
              <option key={id} value={id}>
                {name}
              </option>
            ))}
          </NativeSelect>
        }
      />
      <QueryErrorNotice
        resource="organizations"
        error={query.error}
        hasData={query.data !== undefined}
        onRetry={() => void query.refetch()}
      />
      <AuditLogCard
        key={organizationId}
        scope={{ trail: "installation", organizationId: organizationId || undefined }}
      />
    </PageShell>
  );
}
