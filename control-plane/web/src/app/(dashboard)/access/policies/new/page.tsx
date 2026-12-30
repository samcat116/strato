"use client";

import { Suspense } from "react";
import { useSearchParams } from "next/navigation";

import { PolicyEditor } from "@/components/policies";
import { INSTALLATION } from "@/components/policies/policy-model";
import { useNameOptions, useSystemAdminOptions } from "@/components/policies/use-policy-options";
import { useStartingNames } from "@/components/policies/use-starting-names";
import { DetailPageLoading } from "@/components/ui/detail-page-shell";
import { NoOrganizationSelected, SystemAdminRequired } from "@/components/ui/page-states";
import { useUsers } from "@/lib/hooks";
import { useAuth, useOrganization } from "@/providers";

/** `?where=type/ID` and `?who=type/ID` fill in where it applies and who it is for. */
function NewPolicy() {
  const { currentOrg, isLoading } = useOrganization();
  const params = useSearchParams();
  const where = params.get("where");
  // An organization's own page can show another one than the current.
  const [type, id] = where?.split("/") ?? [];
  const organizationId = type === "organization" && id ? id : currentOrg?.id;
  const start = useStartingNames(organizationId ?? "", {
    where,
    who: params.get("who"),
  });
  if (isLoading || start.isLoading) return <DetailPageLoading />;
  if (!organizationId) return <NoOrganizationSelected />;
  return (
    <PolicyEditor
      key={organizationId}
      organizationId={organizationId}
      place={start.place}
      who={start.who}
    />
  );
}

/** `?who=user/ID` or `?who=service_account/ID` fills in who becomes system admin. */
function NewSystemAdmin() {
  const who = useSearchParams().get("who");
  const { user, isLoading: isAuthLoading } = useAuth();
  const isSystemAdmin = !!user?.isSystemAdmin;
  const { currentOrg } = useOrganization();
  const names = useNameOptions((isSystemAdmin && currentOrg?.id) || "");
  const { isLoading } = useUsers(isSystemAdmin);
  const options = useSystemAdminOptions(isSystemAdmin, names);
  if (isAuthLoading || isLoading || names.isLoading) return <DetailPageLoading />;
  if (!isSystemAdmin) return <SystemAdminRequired task="add a system admin" />;
  return <PolicyEditor who={options.find(({ key }) => key === who)?.item} />;
}

function NewPolicyByPlace() {
  const place = useSearchParams().get("where")?.split("/")[0];
  return place === INSTALLATION.type ? <NewSystemAdmin /> : <NewPolicy />;
}

export default function NewPolicyPage() {
  return (
    <Suspense fallback={<DetailPageLoading />}>
      <NewPolicyByPlace />
    </Suspense>
  );
}
