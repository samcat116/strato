import { useQuery } from "@tanstack/react-query";
import {
  platformOperationsApi,
  type IAMGuardrailUpdateRequest,
} from "@/lib/api/platform-services";
import { ApiError } from "@/lib/api/client";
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
 * itself have those, and a place above that the viewer may not ask about adds
 * none. `places` is the project and what is above it, from the bottom up.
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
          platformOperationsApi
            .attachedGuardrails(type, id, signal)
            .then((list) => list.guardrails)
            .catch((error) => {
              if (error instanceof ApiError && error.status === 403) return [];
              throw error;
            })
        )
      );
      const disabled = attached
        .flat()
        .filter((guardrail) => !guardrail.enabled);
      return {
        places: ancestors,
        guardrails: [...guardrails, ...disabled].sort((a, b) =>
          a.name.localeCompare(b.name)
        ),
      };
    },
  });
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
