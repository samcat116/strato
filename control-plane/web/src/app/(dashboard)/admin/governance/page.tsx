"use client";

import {
  DecisionsSection,
  GovernanceSummary,
  GuardrailsSection,
  HierarchyIntegritySection,
  WhoCanSection,
} from "@/components/governance";
import { PrincipalChecks } from "@/components/governance/principal-checks";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { PageLoading, SystemAdminRequired } from "@/components/ui/page-states";
import { useAuth, useProjectContext } from "@/providers";

export default function GovernancePage() {
  const { user, isLoading } = useAuth();
  const { currentProject } = useProjectContext();

  if (isLoading) return <PageLoading />;
  if (!user?.isSystemAdmin) {
    return <SystemAdminRequired task="view governance operations" />;
  }

  return (
    <PageShell>
      <PageHeader
        title="Governance"
        description="Policy health, authorization decisions, guardrails, and hierarchy integrity"
      />
      <GovernanceSummary />
      <HierarchyIntegritySection />
      {currentProject && (
        <GuardrailsSection
          key={currentProject.id}
          projectId={currentProject.id}
          projectName={currentProject.name}
        />
      )}
      <WhoCanSection />
      <PrincipalChecks />
      <DecisionsSection />
    </PageShell>
  );
}
