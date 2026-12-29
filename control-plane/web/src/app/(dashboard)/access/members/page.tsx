"use client";

import { OrgAccessPage } from "@/components/layout/org-access-page";
import { OrganizationMembersSection } from "@/components/organization-members";

export default function MembersPage() {
  return (
    <OrgAccessPage
      title="Members"
      permission="org:manageMembers"
      info="The people in the current organization and their role on it"
    >
      {({ orgId, canManage }) => (
        <OrganizationMembersSection
          key={orgId}
          orgId={orgId}
          canManage={canManage}
        />
      )}
    </OrgAccessPage>
  );
}
