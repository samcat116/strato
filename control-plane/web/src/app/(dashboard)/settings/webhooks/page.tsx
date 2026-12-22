"use client";

import { WebhooksSection } from "@/components/webhooks";
import { OrgAccessPage } from "@/components/layout/org-access-page";

export default function WebhooksPage() {
  return (
    <OrgAccessPage
      title="Webhooks"
      description="Send signed event notifications to your own services."
    >
      {({ orgId, canManage }) => (
        <WebhooksSection orgId={orgId} canManage={canManage} />
      )}
    </OrgAccessPage>
  );
}
