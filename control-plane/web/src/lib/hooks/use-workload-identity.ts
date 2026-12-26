import { keepPreviousData, useInfiniteQuery, useQuery } from "@tanstack/react-query";
import {
  workloadIdentityApi,
  type WorkloadIdentityFilters,
} from "@/lib/api/workload-identity";
import { workloadRegistrationsApi } from "@/lib/api/platform-services";
import type { WorkloadIdentity } from "@/types/api";
import { useInvalidatingMutation } from "./use-invalidating-mutation";

const PAGE_SIZE = 100;
const REFRESH_MS = 30_000;

/** What SPIRE reports. System administrators only. */
export function useWorkloadIdentity(enabled: boolean) {
  return useQuery({
    queryKey: ["workload-identity"],
    queryFn: ({ signal }) => workloadIdentityApi.overview(signal),
    enabled,
    refetchInterval: REFRESH_MS,
  });
}

/** How the guests of every host are doing. System administrators only. */
export function useWorkloadIdentityHosts(enabled: boolean) {
  return useQuery({
    queryKey: ["workload-identity", "hosts"],
    queryFn: ({ signal }) => workloadIdentityApi.hosts(signal),
    enabled,
    refetchInterval: REFRESH_MS,
  });
}

export function useWorkloadIdentities(
  organizationId: string,
  filters: WorkloadIdentityFilters
) {
  return useInfiniteQuery({
    queryKey: ["workload-identities", organizationId, filters],
    queryFn: ({ pageParam, signal }) =>
      workloadIdentityApi.list(
        organizationId,
        filters,
        { limit: PAGE_SIZE, offset: pageParam },
        signal
      ),
    initialPageParam: 0,
    getNextPageParam: ({ offset, items, total }) =>
      items.length > 0 && offset + items.length < total
        ? offset + items.length
        : undefined,
    enabled: !!organizationId,
    placeholderData: keepPreviousData,
    refetchInterval: REFRESH_MS,
  });
}

/**
 * One identity by its id. A change can move an identity off the list, such as
 * taking away a VM's only role, and its details must stay open.
 */
export function useWorkloadIdentityById(organizationId: string, id: string | undefined) {
  return useQuery({
    queryKey: ["workload-identities", organizationId, "one", id],
    queryFn: async ({ signal }) => {
      const page = await workloadIdentityApi.list(
        organizationId,
        { id },
        { limit: 1, offset: 0 },
        signal
      );
      return page.items[0] ?? null;
    },
    enabled: !!organizationId && !!id,
  });
}

export function useCertificateIssuer(organizationId: string) {
  return useQuery({
    queryKey: ["workload-identities", organizationId, "issuer"],
    queryFn: ({ signal }) => workloadIdentityApi.issuer(organizationId, signal),
    enabled: !!organizationId,
  });
}

const identityKeys = () => [
  ["workload-identities"],
  ["workload-identity"],
  ["vms"],
  ["sandboxes"],
  ["project-members"],
];

export function useSetCertificate() {
  return useInvalidatingMutation(
    ({ identity, enabled }: { identity: WorkloadIdentity; enabled: boolean }) =>
      workloadIdentityApi.setCertificate(identity, enabled),
    identityKeys
  );
}

/** Takes an identity away for good, with its roles. System administrators only. */
export function useRevokeIdentity() {
  return useInvalidatingMutation(workloadRegistrationsApi.delete, () => [
    ...identityKeys(),
    ["workload-registrations"],
  ]);
}
