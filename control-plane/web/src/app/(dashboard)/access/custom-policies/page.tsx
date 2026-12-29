"use client";

import { PoliciesSection } from "@/components/iam";
import { OrgAccessPage } from "@/components/layout/org-access-page";

export default function CustomPoliciesPage() {
  return (
    <OrgAccessPage
      title="Custom Cedar Policies"
      permission="iam:setPolicy"
      info="Cedar rules from before there were policies. A forbid always wins, even over a role."
    >
      {({ orgId, canManage }) => (
        <PoliciesSection ownerType="organization" ownerId={orgId} canManage={canManage} />
      )}
    </OrgAccessPage>
  );
}
