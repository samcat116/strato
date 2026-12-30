import { useQuery, type MutationFunction } from "@tanstack/react-query";

import { accessPoliciesApi, type AccessPolicyScope } from "@/lib/api/access-policies";
import { useAuth } from "@/providers";
import type {
  AccessPolicy,
  AccessPolicyCreateRequest,
  AccessPolicyPreviewRequest,
  AccessPolicyUpdateRequest,
} from "@/types/api";
import { useInvalidatingMutation } from "./use-invalidating-mutation";

/**
 * Policies decide what the viewer may do, so a change can move every check. The
 * list of users says who is system admin, and that of identities what they may
 * do. A policy marks the labels it reads, and can lock them.
 */
const affected = () => [
  ["access-policies"],
  ["permissions"],
  ["users"],
  ["workload-identities"],
  ["label-keys"],
  ["label-locks"],
  ["own-labels"],
];

/**
 * Whether the viewer is system admin is part of the session, which isn't a query.
 * It is read again too, or the admin pages stay for someone who just gave that up.
 */
function usePolicyMutation<TData, TVariables>(mutationFn: MutationFunction<TData, TVariables>) {
  const { refresh } = useAuth();
  return useInvalidatingMutation(async (variables: TVariables, context) => {
    const result = await mutationFn(variables, context);
    await refresh();
    return result;
  }, affected);
}

export function useAccessPolicies(scope: AccessPolicyScope | null) {
  return useQuery({
    queryKey: ["access-policies", "list", scope],
    queryFn: ({ signal }) => accessPoliciesApi.list(scope!, signal),
    enabled: !!scope,
  });
}

/** One policy to edit. An edit must start from the latest one, so it isn't kept. */
export function useAccessPolicy(id: string) {
  return useQuery({
    queryKey: ["access-policies", "detail", id],
    queryFn: ({ signal }) => accessPoliciesApi.get(id, signal),
    enabled: !!id,
    gcTime: 0,
    refetchOnWindowFocus: false,
  });
}

/** What was used of a policy. Each revision has its own answer, which suggests an edit of it. */
export function useAccessPolicyUsage({ id, revision }: Pick<AccessPolicy, "id" | "revision">) {
  return useQuery({
    queryKey: ["access-policies", "usage", id, revision],
    queryFn: ({ signal }) => accessPoliciesApi.usage(id, signal),
  });
}

export function useAccessPolicyPreview(request: AccessPolicyPreviewRequest | null) {
  return useQuery({
    queryKey: ["access-policies", "preview", request],
    queryFn: ({ signal }) => accessPoliciesApi.preview(request!, signal),
    enabled: !!request,
    // A refusal is the answer here, not something to try again.
    retry: false,
    // The old answer stays while the new one loads, so the panel doesn't jump.
    placeholderData: (previous) => previous,
  });
}

export function useCreateAccessPolicy() {
  return usePolicyMutation((data: AccessPolicyCreateRequest) => accessPoliciesApi.create(data));
}

export function useUpdateAccessPolicy() {
  return usePolicyMutation(({ id, data }: { id: string; data: AccessPolicyUpdateRequest }) =>
    accessPoliciesApi.update(id, data)
  );
}

export function useDeleteAccessPolicy() {
  return usePolicyMutation((id: string) => accessPoliciesApi.delete(id));
}

export function useDetachAccessPolicy() {
  return usePolicyMutation((id: string) => accessPoliciesApi.detach(id));
}
