"use client";

import { PageLoading, SystemAdminRequired } from "@/components/ui/page-states";
import { WorkloadRegistrationsPageContent } from "@/components/workload-identity";
import { useAuth } from "@/providers";

export default function WorkloadRegistrationsPage() {
  const { user, isLoading } = useAuth();

  if (isLoading) return <PageLoading />;
  if (!user?.isSystemAdmin) {
    return <SystemAdminRequired task="see the workload registrations" />;
  }
  return <WorkloadRegistrationsPageContent />;
}
