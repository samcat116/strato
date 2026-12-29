import { useQueries, useQuery, useQueryClient } from "@tanstack/react-query";

import { ApiError } from "@/lib/api/client";
import {
  bucketsApi,
  objectStorageApi,
  objectStorageGatewaysApi,
  type ObjectStorageSpace,
} from "@/lib/api/object-storage";

/** The site's agent works on it, or tries again soon. */
const isUnsettled = (item: { status: string; isEmptying?: boolean }) =>
  item.status !== "ready" || !!item.isEmptying;

const pollInterval = (items: { status: string; isEmptying?: boolean }[] | undefined) =>
  items?.some(isUnsettled) ? 3_000 : 30_000;

export function useBuckets(projectId: string | undefined) {
  return useQuery({
    queryKey: ["buckets", { projectId }],
    queryFn: ({ signal }) => bucketsApi.list(projectId!, signal),
    enabled: !!projectId,
    refetchInterval: ({ state }) => pollInterval(state.data),
  });
}

/** The space that a project has at its sites. */
export function useObjectStorageSpaces(projectId: string | undefined) {
  return useQuery({
    queryKey: ["object-storage", { projectId }],
    queryFn: ({ signal }) => objectStorageApi.list(projectId!, signal),
    enabled: !!projectId,
    refetchInterval: ({ state }) => pollInterval(state.data),
  });
}

/** The project's access keys at all of `spaces`. */
export function useObjectStorageKeys(spaces: ObjectStorageSpace[]) {
  return useQueries({
    queries: spaces.map(({ projectId, siteId }) => ({
      queryKey: ["object-storage-keys", { projectId, siteId }],
      queryFn: ({ signal }: { signal: AbortSignal }) =>
        objectStorageApi.listKeys(projectId, siteId, signal),
      refetchInterval: ({ state }: { state: { data?: { status: string }[] } }) =>
        pollInterval(state.data),
    })),
    combine: (results) => ({
      keys: results.flatMap(({ data }) => data ?? []),
      isLoading: results.some(({ isLoading }) => isLoading),
      hasData: results.every(({ data }) => data !== undefined),
      error: results.find(({ error }) => error)?.error ?? null,
      refetch: () => results.forEach(({ refetch }) => void refetch()),
    }),
  });
}

/** A site's S3 gateway, or null if it has none. */
export function objectStorageGatewayQuery(siteId: string) {
  return {
    queryKey: ["sites", siteId, "object-storage"],
    queryFn: async ({ signal }: { signal: AbortSignal }) => {
      try {
        return await objectStorageGatewaysApi.get(siteId, signal);
      } catch (error) {
        if (error instanceof ApiError && error.status === 404) return null;
        throw error;
      }
    },
  };
}

export function useInvalidateObjectStorage() {
  const queryClient = useQueryClient();
  return () =>
    Promise.all(
      ["buckets", "object-storage", "object-storage-keys", "quotas"].map((key) =>
        queryClient.invalidateQueries({ queryKey: [key] })
      )
    );
}
