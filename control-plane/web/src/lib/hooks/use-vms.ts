import { useQuery } from "@tanstack/react-query";
import { vmsApi } from "@/lib/api/vms";
import { useInvalidatingMutation } from "@/lib/hooks/use-invalidating-mutation";
import { useOrganization } from "@/providers";
import type { VMMigration } from "@/types/api";
import { makeResourceQueryHooks } from "./use-resource-queries";

const hooks = makeResourceQueryHooks({
  queryKey: "vms",
  scopeKey: "orgId",
  list: (organizationId, signal) => vmsApi.list(organizationId, signal),
  get: (id, signal) => vmsApi.get(id, signal),
  listSnapshots: (id, signal) => vmsApi.listSnapshots(id, signal),
  listRefetchInterval: 5000, // Poll every 5 seconds
});

export function useVMs() {
  const { currentOrg, isLoading: orgLoading } = useOrganization();
  return hooks.useList(currentOrg?.id, { enabled: !orgLoading });
}

export const useVM = hooks.useDetail;
export const useVMSnapshots = hooks.useSnapshots;
export const useInvalidateVMs = hooks.useInvalidate;

/** What the CPU type of a project's VMs can be. It changes only as hosts join or leave. */
export function useVMCPUTypes(projectId?: string) {
  return useQuery({
    queryKey: ["vm-cpu-types", projectId],
    queryFn: ({ signal }) => vmsApi.cpuTypes(projectId!, signal),
    enabled: !!projectId,
    staleTime: 60_000,
  });
}

/** Whether a move still holds the VM. Until it ends, other changes are refused. */
export function isMoveActive(move: VMMigration): boolean {
  return !["succeeded", "failed", "cancelled"].includes(move.status);
}

/** A VM's moves between hosts, newest first (STR-13). */
export function useVMMigrations(id: string, options?: { enabled?: boolean }) {
  return useQuery({
    queryKey: ["vms", id, "migrations"],
    queryFn: ({ signal }) => vmsApi.listMigrations(id, signal),
    enabled: !!id && options?.enabled !== false,
    refetchInterval: (query) =>
      query.state.data?.some(isMoveActive) ? 2000 : 15_000,
  });
}

export function useMigrateVM(id: string) {
  return useInvalidatingMutation(
    (targetAgentId: string | undefined) => vmsApi.migrate(id, targetAgentId),
    () => [["vms", id]],
  );
}

export function useCancelVMMigration(id: string) {
  return useInvalidatingMutation(
    (request: string | { migrationId: string; targetIsGone: true }) =>
      typeof request === "string" ? vmsApi.cancelMigration(id, request)
        : vmsApi.cancelMigration(id, request.migrationId, request.targetIsGone),
    () => [["vms", id]],
  );
}
