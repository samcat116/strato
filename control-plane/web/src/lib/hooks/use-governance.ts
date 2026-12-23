import { useQuery } from "@tanstack/react-query";
import {
  platformOperationsApi,
  type IAMGuardrailCreateRequest,
} from "@/lib/api/platform-services";
import { useInvalidatingMutation } from "./use-invalidating-mutation";

// Everything here but the guardrails is for system administrators only, so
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

export function useDecisionLogs(limit: number) {
  return useQuery({
    queryKey: ["iam-decision-logs", limit],
    queryFn: ({ signal }) =>
      platformOperationsApi.listDecisionLogs(limit, signal),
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

/** The guardrails in force on a project, inherited ones included. */
export function useProjectGuardrails(projectId: string) {
  return useQuery({
    queryKey: ["iam-guardrails", { projectId }],
    queryFn: ({ signal }) =>
      platformOperationsApi.listGuardrails("project", projectId, signal),
    select: (data) => data.guardrails,
  });
}

export function useCreateGuardrail() {
  return useInvalidatingMutation(
    (data: IAMGuardrailCreateRequest) =>
      platformOperationsApi.createGuardrail(data),
    () => [["iam-guardrails"], ["iam-policy-version"]]
  );
}

export function useDeleteGuardrail() {
  return useInvalidatingMutation(
    (id: string) => platformOperationsApi.deleteGuardrail(id),
    () => [["iam-guardrails"], ["iam-policy-version"]]
  );
}
