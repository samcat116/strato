"use client";

import { WebhooksSection } from "@/components/webhooks";
import { OrgAccessPage } from "@/components/layout/org-access-page";
import { OrgIntegrationAccess } from "@/components/layout/org-integration-access";

export default function WebhooksPage() {
  return (
    <OrgAccessPage
      title="Webhooks"
      info="Webhooks deliver signed HTTP POST notifications to your endpoints when events happen: operations completing or failing, VM state changes, agents connecting or disconnecting, and quota thresholds. Endpoints that fail continuously are disabled automatically."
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
