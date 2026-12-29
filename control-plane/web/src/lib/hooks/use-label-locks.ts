import { useQuery } from "@tanstack/react-query";
import { api } from "@/lib/api/client";
import type { components } from "@/types/openapi";
import { useInvalidatingMutation } from "./use-invalidating-mutation";

export type LabelLock = components["schemas"]["LabelLock"];
type CreateLabelLockRequest = components["schemas"]["CreateLabelLockRequest"];

const path = (organizationId: string) => `/api/organizations/${organizationId}/label-locks`;
// The keys that are suggested come with their locks.
const invalidations = () => [["label-locks"], ["label-keys"]];

export function useLabelLocks(organizationId: string) {
  return useQuery({
    queryKey: ["label-locks", organizationId],
    queryFn: async ({ signal }) =>
      (await api.get<{ items: LabelLock[] }>(path(organizationId), undefined, signal)).items,
  });
}

export function useLockLabel(organizationId: string) {
  return useInvalidatingMutation(
    (data: CreateLabelLockRequest) => api.post<LabelLock>(path(organizationId), data),
    invalidations
  );
}

export function useUnlockLabel(organizationId: string) {
  return useInvalidatingMutation(
    (lockId: string) => api.delete<void>(`${path(organizationId)}/${lockId}`),
    invalidations
  );
}
