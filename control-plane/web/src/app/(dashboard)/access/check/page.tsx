"use client";

import { GuardrailsSection, WhoCanSection } from "@/components/governance";
import { PrincipalChecks } from "@/components/governance/principal-checks";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { NoOrganizationSelected, PageLoading } from "@/components/ui/page-states";
import { usePermissions } from "@/lib/hooks";
import { useOrganization, useProjectContext } from "@/providers";

export default function CheckAccessPage() {
  const { currentOrg, isLoading } = useOrganization();
  const { currentProject } = useProjectContext();
  const { permissions } = usePermissions(
    currentProject
      ? [
          {
            key: "read",
            action: "iam:readPolicy",
            node: { type: "project", id: currentProject.id },
          },
        ]
      : []
  );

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
      {currentProject && permissions.read && (
        <GuardrailsSection
          key={currentProject.id}
          projectId={currentProject.id}
          projectName={currentProject.name}
        />
      )}
    </PageShell>
  );
}
