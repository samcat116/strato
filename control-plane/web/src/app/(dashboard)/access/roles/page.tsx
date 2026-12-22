"use client";

import { RolesSection } from "@/components/iam";
import { OrgAccessPage } from "@/components/layout/org-access-page";

export default function RolesPage() {
  return (
    <OrgAccessPage
      title="Roles"
      description="Define roles and the permissions they grant."
    >
      {({ orgId, canManage }) => (
        <RolesSection ownerType="organization" ownerId={orgId} canManage={canManage} />
      )}
    </OrgAccessPage>
  );
}
