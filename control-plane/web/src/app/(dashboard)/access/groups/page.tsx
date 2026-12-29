"use client";

import { GroupsSection } from "@/components/organization-groups";
import { OrgAccessPage } from "@/components/layout/org-access-page";

export default function GroupsPage() {
  return (
    <OrgAccessPage
      title="Groups"
      permission="group:manage"
      info="Manage groups and the members that belong to them."
    >
      {({ orgId, canManage }) => (
        <GroupsSection orgId={orgId} canManage={canManage} />
      )}
    </OrgAccessPage>
  );
}
