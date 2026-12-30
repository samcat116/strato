"use client";

import { WhoCanSection } from "@/components/governance";
import { PrincipalChecks } from "@/components/governance/principal-checks";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { NoOrganizationSelected, PageLoading } from "@/components/ui/page-states";
import { useOrganization } from "@/providers";

export default function CheckAccessPage() {
  const { currentOrg, isLoading } = useOrganization();

  if (isLoading) return <PageLoading />;
  if (!currentOrg) return <NoOrganizationSelected />;

  return (
    <PageShell>
      <PageHeader
        title="Check Access"
        info="Find out who can do something, and what one person or machine can do. You can ask about anything whose policies you may read."
      />
      <WhoCanSection />
      <PrincipalChecks />
    </PageShell>
  );
}
