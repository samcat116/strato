"use client";

import { RolesSection } from "@/components/iam";
import { OrgAccessPage } from "@/components/layout/org-access-page";

export default function RolesPage() {
  return (
    <OrgAccessPage
      title="Roles"
      info="Named sets of actions. Give one to a member here or on a project."
    >
      {({ orgId, canManage }) => (
        <RolesSection ownerType="organization" ownerId={orgId} canManage={canManage} />
      )}
    </OrgAccessPage>
  );
}
