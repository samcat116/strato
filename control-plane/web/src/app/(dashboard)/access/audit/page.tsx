"use client";

import { AuditLogCard } from "@/components/audit/audit-log-card";
import { OrgAccessPage } from "@/components/layout/org-access-page";

/** The trail of the current organization. The installation's is in System. */
export default function OrganizationAuditLogPage() {
  return (
    <OrgAccessPage
      title="Audit Log"
      permission="org:readAuditLog"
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
            You need the permission org:readAuditLog to view this organization&apos;s
            audit log.
          </p>
        )
      }
    </OrgAccessPage>
  );
}
