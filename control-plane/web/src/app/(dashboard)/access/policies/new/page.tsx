"use client";

import { Suspense } from "react";
import { useSearchParams } from "next/navigation";

import { PolicyEditor } from "@/components/policies";
import { useStartingNames } from "@/components/policies/use-starting-names";
import { DetailPageLoading } from "@/components/ui/detail-page-shell";
import { NoOrganizationSelected } from "@/components/ui/page-states";
import { useOrganization } from "@/providers";

/** `?where=type/ID` and `?who=type/ID` fill in where it applies and who it is for. */
function NewPolicy() {
  const { currentOrg, isLoading } = useOrganization();
  const params = useSearchParams();
  const start = useStartingNames(currentOrg?.id ?? "", {
    where: params.get("where"),
    who: params.get("who"),
  });
  if (isLoading || start.isLoading) return <DetailPageLoading />;
  if (!currentOrg) return <NoOrganizationSelected />;
  return (
    <PolicyEditor
      key={currentOrg.id}
      organizationId={currentOrg.id}
      place={start.place}
      who={start.who}
    />
  );
}

export default function NewPolicyPage() {
  return (
    <Suspense fallback={<DetailPageLoading />}>
      <NewPolicy />
    </Suspense>
  );
}
