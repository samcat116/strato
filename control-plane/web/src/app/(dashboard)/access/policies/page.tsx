"use client";

import { PoliciesSection } from "@/components/iam";
import { OrgAccessPage } from "@/components/layout/org-access-page";

export default function PoliciesPage() {
  return (
    <OrgAccessPage
      title="Policies"
      info="Cedar policies that permit or forbid actions across the organization. A forbid ceilings access even over a role grant."
    >
      {({ orgId, canManage }) => (
        <PoliciesSection ownerType="organization" ownerId={orgId} canManage={canManage} />
      )}
    </OrgAccessPage>
  );
}
