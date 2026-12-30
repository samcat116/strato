"use client";

import {
  DecisionsSection,
  GovernanceSummary,
  HierarchyIntegritySection,
} from "@/components/governance";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { PageLoading, SystemAdminRequired } from "@/components/ui/page-states";
import { useAuth } from "@/providers";

export default function GovernancePage() {
  const { user, isLoading } = useAuth();

  if (isLoading) return <PageLoading />;
  if (!user?.isSystemAdmin) {
    return <SystemAdminRequired task="view governance operations" />;
  }

  return (
    <PageShell>
      <PageHeader
        title="Governance"
        info="Authorization decisions across the installation, and whether the folder tree is intact"
      />
      <GovernanceSummary />
      <HierarchyIntegritySection />
      <DecisionsSection />
    </PageShell>
  );
}
