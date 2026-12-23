import { useQuery } from "@tanstack/react-query";
import { operationsApi } from "@/lib/api/operations";

/**
 * Recent operations on a VM or sandbox. The key sits under the resource's own,
 * so MutationWatcher's invalidations refresh the history as well.
 */
export function useOperationHistory(kind: "vms" | "sandboxes", id: string) {
  return useQuery({
    queryKey: [kind, id, "operations"],
    queryFn: ({ signal }) => operationsApi.listFor(kind, id, signal),
    refetchInterval: 10_000,
  });
}
