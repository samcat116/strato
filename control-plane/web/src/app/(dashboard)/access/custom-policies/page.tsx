"use client";

import { PoliciesSection } from "@/components/iam";
import { OrgAccessPage } from "@/components/layout/org-access-page";

export default function CustomPoliciesPage() {
  return (
    <OrgAccessPage
      title="Custom Policies"
      permission="iam:setPolicy"
      info="Cedar policies that permit or forbid actions in the organization. A forbid always wins, even over a role."
    >
      {({ orgId, canManage }) => (
        <PoliciesSection ownerType="organization" ownerId={orgId} canManage={canManage} />
      )}
    </OrgAccessPage>
  );
}
