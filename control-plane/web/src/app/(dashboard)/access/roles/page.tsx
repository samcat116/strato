"use client";

import { RolesSection } from "@/components/iam";
import { OrgAccessPage } from "@/components/layout/org-access-page";

export default function RolesPage() {
  return (
    <OrgAccessPage
      title="Roles"
      info="Roles are named sets of actions, written as Cedar permits. Bind them to members here or on projects."
    >
      {({ orgId, canManage }) => (
        <RolesSection ownerType="organization" ownerId={orgId} canManage={canManage} />
      )}
    </OrgAccessPage>
  );
}
