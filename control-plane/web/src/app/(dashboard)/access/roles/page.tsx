"use client";

import { useState } from "react";
import { PrincipalChecks } from "@/components/governance/principal-checks";
import { Button } from "@/components/ui/button";
import { RolesSection } from "@/components/iam";
import { OrgAccessPage } from "@/components/layout/org-access-page";

export default function RolesPage() {
  const [checking, setChecking] = useState(false);
  return (
    <OrgAccessPage
      title="Roles"
      permission="iam:setPolicy"
      info="Named sets of actions. Give one to a member here or on a project."
    >
      {({ orgId, canManage }) => (
        <>
          <RolesSection ownerType="organization" ownerId={orgId} canManage={canManage} />
          <Button variant="outline" aria-expanded={checking} onClick={() => setChecking(!checking)}>
            {checking ? "Hide permission checks" : "Check permissions"}
          </Button>
          {checking && <PrincipalChecks />}
        </>
      )}
    </OrgAccessPage>
  );
}
