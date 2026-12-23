"use client";

import { WebhooksSection } from "@/components/webhooks";
import { OrgAccessPage } from "@/components/layout/org-access-page";
import { OrgIntegrationAccess } from "@/components/layout/org-integration-access";

export default function WebhooksPage() {
  return (
    <OrgAccessPage
      title="Webhooks"
      description="Send signed event notifications to your own services."
    >
      {({ orgId }) => (
        <OrgIntegrationAccess orgId={orgId} service="webhook" resource="webhooks">
          {({ canManage }) => (
            <WebhooksSection orgId={orgId} canManage={canManage} />
          )}
        </OrgIntegrationAccess>
      )}
    </OrgAccessPage>
  );
}
