"use client";

import { WebhooksSection } from "@/components/webhooks";
import { OrgAccessPage } from "@/components/layout/org-access-page";
import { OrgIntegrationAccess } from "@/components/layout/org-integration-access";

export default function WebhooksPage() {
  return (
    <OrgAccessPage
      title="Webhooks"
      info="Webhooks send a signed HTTP POST to your endpoint when something happens, such as a VM changing state or an operation failing. An endpoint that keeps failing is turned off."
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
