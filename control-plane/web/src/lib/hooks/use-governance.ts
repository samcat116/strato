import { useQuery } from "@tanstack/react-query";
import { platformOperationsApi } from "@/lib/api/platform-services";
import { useInvalidatingMutation } from "./use-invalidating-mutation";

// Everything here is for system administrators only, so
// render the callers only for them.

export function usePolicySetVersion() {
  return useQuery({
    queryKey: ["iam-policy-version"],
    queryFn: ({ signal }) => platformOperationsApi.policySetVersion(signal),
  });
}

export function useDecisionSummary(sinceHours: number) {
  return useQuery({
    queryKey: ["iam-decision-summary", sinceHours],
    queryFn: ({ signal }) =>
      platformOperationsApi.decisionSummary(sinceHours, signal),
    refetchInterval: 30_000,
  });
}

export function useDecisionLogs(limit: number, beforeId?: string) {
  return useQuery({
    queryKey: ["iam-decision-logs", limit, beforeId],
    queryFn: ({ signal }) =>
      platformOperationsApi.listDecisionLogs(limit, signal, beforeId),
  });
}

export function useHierarchyValidation() {
  return useQuery({
    queryKey: ["hierarchy-validation"],
    queryFn: ({ signal }) => platformOperationsApi.validateHierarchy(signal),
  });
}

/** Rebuilding a path is the only repair the server knows. */
export function useRepairHierarchyIssues() {
  return useInvalidatingMutation(
    (issueIds: string[]) =>
      platformOperationsApi.repairHierarchy({
        specificIssues: issueIds,
        repairOptions: { rebuildPaths: true },
      }),
    () => [["hierarchy-validation"], ["hierarchy"]]
  );
}
