"use client";

import { PageLoading, SystemAdminRequired } from "@/components/ui/page-states";
import {
  WorkloadIdentityView,
  WorkloadRegistrationsSection,
} from "@/components/workload-identity";
import {
  useWorkloadIdentity,
  workloadIdentityErrorMessage,
} from "@/lib/hooks/use-workload-identity";
import { useAuth } from "@/providers";

export default function WorkloadIdentityPage() {
  const { user, isLoading: isAuthLoading } = useAuth();
  const isSystemAdmin = !!user?.isSystemAdmin;
  const { data, isLoading, error } = useWorkloadIdentity(isSystemAdmin);

  if (isAuthLoading) return <PageLoading />;
  if (!isSystemAdmin) return <SystemAdminRequired task="view workload identity" />;

  return (
    <WorkloadIdentityView
      data={data}
      isLoading={isLoading}
      errorMessage={
        error
          ? workloadIdentityErrorMessage(error, "Failed to load workload identity data")
          : undefined
      }
    >
      <WorkloadRegistrationsSection />
    </WorkloadIdentityView>
  );
}
