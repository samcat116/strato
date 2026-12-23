"use client";

import { WebhooksSection } from "@/components/webhooks";
import { OrgAccessPage } from "@/components/layout/org-access-page";
import { PageLoading } from "@/components/ui/page-states";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { usePermissions } from "@/lib/hooks";

export default function WebhooksPage() {
  return (
    <OrgAccessPage
      title="Webhooks"
      description="Send signed event notifications to your own services."
    >
      {({ orgId }) => <OrganizationWebhooks orgId={orgId} />}
    </OrgAccessPage>
  );
}

/** Webhooks have their own permissions, separate from managing the organization. */
function OrganizationWebhooks({ orgId }: { orgId: string }) {
  const node = { type: "organization" as const, id: orgId };
  const { permissions, isLoading, error, refetch } = usePermissions([
    { key: "read_webhooks", action: "webhook:read", node },
    { key: "manage_webhooks", action: "webhook:manage", node },
  ]);

  if (isLoading) return <PageLoading />;
  if (error) {
    return (
      <QueryErrorNotice
        resource="webhook access"
        error={error}
        hasData={false}
        onRetry={() => void refetch()}
      />
    );
  }
  if (!permissions.read_webhooks) {
    return (
      <p className="py-8 text-center text-muted-foreground">
        You need the organization admin role to view its webhooks.
      </p>
    );
  }
  return (
    <WebhooksSection orgId={orgId} canManage={permissions.manage_webhooks} />
  );
}
