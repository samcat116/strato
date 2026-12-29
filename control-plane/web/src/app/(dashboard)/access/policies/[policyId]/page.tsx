"use client";

import { useParams } from "next/navigation";

import { PolicyEditor } from "@/components/policies";
import { DetailPageLoading } from "@/components/ui/detail-page-shell";
import { DetailQueryError } from "@/components/ui/detail-query-error";
import { useAccessPolicy } from "@/lib/hooks";

export default function PolicyPage() {
  const { policyId } = useParams<{ policyId: string }>();
  const { data: policy, isLoading, error, refetch } = useAccessPolicy(policyId);
  if (isLoading) return <DetailPageLoading />;
  if (!policy) {
    return (
      <DetailQueryError
        resourceName="Policy"
        backHref="/access/policies"
        backLabel="Back to Policies"
        error={error}
        onRetry={() => void refetch()}
      />
    );
  }
  return (
    // The editor keeps the policy that it opened with, so it starts over when
    // the policy no longer comes from files.
    <PolicyEditor
      key={`${policy.id}/${policy.canDetach}`}
      organizationId={policy.organizationId}
      policy={policy}
    />
  );
}
