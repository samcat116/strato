"use client";

import { Suspense } from "react";

import { OrgAccessPage } from "@/components/layout/org-access-page";
import { OlderRules } from "@/components/iam";
import { PolicyList } from "@/components/policies";

export default function PoliciesPage() {
  return (
    <OrgAccessPage
      title="Policies"
      info="A policy says what is allowed or blocked, for whom, where and until when. Nobody has access without one."
    >
      {({ orgId }) => (
        <>
          <OlderRules organizationId={orgId} />
          <Suspense>
            <PolicyList key={orgId} organizationId={orgId} />
          </Suspense>
        </>
      )}
    </OrgAccessPage>
  );
}
