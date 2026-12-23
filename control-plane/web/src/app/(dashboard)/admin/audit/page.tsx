"use client";

import { useState } from "react";

import { AuditLogCard } from "@/components/audit/audit-log-card";
import { OrgAccessPage } from "@/components/layout/org-access-page";
import { NativeSelect } from "@/components/ui/native-select";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { PageLoading } from "@/components/ui/page-states";
import { useAuth, useOrganization } from "@/providers";

/**
 * System administrators read the whole installation's trail and can narrow it
 * to the current organization. Organization admins read their organization's.
 */
export default function AuditLogPage() {
  const { user, isLoading } = useAuth();

  if (isLoading) return <PageLoading />;
  return user?.isSystemAdmin ? <InstallationAudit /> : <OrganizationAudit />;
}

function InstallationAudit() {
  const { currentOrg } = useOrganization();
  const [onlyCurrentOrg, setOnlyCurrentOrg] = useState(false);
  const organizationId = onlyCurrentOrg ? currentOrg?.id : undefined;

  return (
    <PageShell>
      <PageHeader
        title="Audit Log"
        description={
          organizationId
            ? `API activity in ${currentOrg?.name}`
            : "Authentication and API activity across this Strato installation"
        }
        actions={
          currentOrg && (
            <NativeSelect
              aria-label="Audit scope"
              className="w-56"
              value={onlyCurrentOrg ? "organization" : "installation"}
              onChange={(event) =>
                setOnlyCurrentOrg(event.target.value === "organization")
              }
            >
              <option value="installation">All organizations</option>
              <option value="organization">{currentOrg.name}</option>
            </NativeSelect>
          )
        }
      />
      <AuditLogCard
        key={organizationId ?? "all"}
        scope={{ trail: "installation", organizationId }}
      />
    </PageShell>
  );
}

function OrganizationAudit() {
  return (
    <OrgAccessPage
      title="Audit Log"
      description="API activity in the current organization"
    >
      {({ orgId, canManage }) =>
        canManage ? (
          <AuditLogCard
            key={orgId}
            scope={{ trail: "organization", organizationId: orgId }}
          />
        ) : (
          <p className="py-8 text-center text-muted-foreground">
            You need the organization admin role to view its audit log.
          </p>
        )
      }
    </OrgAccessPage>
  );
}
