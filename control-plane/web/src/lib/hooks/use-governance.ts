import { useQuery } from "@tanstack/react-query";
import {
  platformOperationsApi,
  type IAMGuardrailCreateRequest,
  type IAMGuardrailUpdateRequest,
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

// A guardrail marks the labels it reads, and can lock them.
const guardrailInvalidations = () => [
  ["iam-guardrails"],
  ["iam-policy-version"],
  ["label-keys"],
  ["label-locks"],
];

/**
 * The guardrails set on a project and on everything above it. Disabled ones are
 * included so that they can be enabled again; only the lists for each node
 * itself have those.
 */
export function useProjectGuardrails(projectId: string) {
  return useQuery({
    queryKey: ["iam-guardrails", { projectId }],
    queryFn: async ({ signal }) => {
      const { ancestors = [], guardrails } =
        await platformOperationsApi.effectiveGuardrails(
          "project",
          projectId,
          signal
        );
      const attached = await Promise.all(
        ancestors.map(({ type, id }) =>
          platformOperationsApi.attachedGuardrails(type, id, signal)
        )
      );
      const disabled = attached
        .flatMap((list) => list.guardrails)
        .filter((guardrail) => !guardrail.enabled);
      return [...guardrails, ...disabled].sort((a, b) =>
        a.name.localeCompare(b.name)
      );
    },
  });
}

export function useCreateGuardrail() {
  return useInvalidatingMutation(
    (data: IAMGuardrailCreateRequest) =>
      platformOperationsApi.createGuardrail(data),
    guardrailInvalidations
  );
}

export function useUpdateGuardrail() {
  return useInvalidatingMutation(
    ({ id, data }: { id: string; data: IAMGuardrailUpdateRequest }) =>
      platformOperationsApi.updateGuardrail(id, data),
    guardrailInvalidations
  );
}

export function useDeleteGuardrail() {
  return useInvalidatingMutation(
    (id: string) => platformOperationsApi.deleteGuardrail(id),
    guardrailInvalidations
  );
}
