import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { toast } from "sonner";
import { agentsApi, type AgentUpdateRequest } from "@/lib/api/agents";
import { ApiError } from "@/lib/api/client";
import { useInvalidatingMutation } from "@/lib/hooks/use-invalidating-mutation";
import { useOrganization } from "@/providers";
import type { AgentDisconnectUnconfirmed } from "@/types/api";

/** A forbidden query should stop polling. */
export function isAgentsForbidden(error: unknown): boolean {
  return error instanceof ApiError && error.status === 403;
}

export function useAgents() {
  return useAgentListQuery([], agentsApi.list);
}

export function useAgentPage(cursor: string, query: string, filters: string[]) {
  return useAgentListQuery(["page", cursor, query, filters], (org, signal) =>
    agentsApi.page(org, cursor, query, filters, signal)
  );
}

export function useAgentOverview(hosts: string[], enabled = true) {
  return useAgentListQuery(
    ["overview", hosts],
    (org, signal) => agentsApi.overview(org, hosts, signal),
    enabled
  );
}

function useAgentListQuery<T>(
  key: unknown[],
  load: (org: string | undefined, signal: AbortSignal) => Promise<T>,
  enabled = true
) {
  const { currentOrg, isLoading: orgLoading } = useOrganization();
  const organizationId = currentOrg?.id;

  return useQuery({
    // The org id belongs in the key, not just the request: it makes an org
    // switch refetch on its own, rather than relying on switchOrg remembering
    // to invalidate this query.
    queryKey: ["agents", { orgId: organizationId ?? null }, ...key],
    queryFn: ({ signal }) => load(organizationId, signal),
    // Wait for org resolution so the first fetch is already scoped — an
    // unscoped fetch would flash the whole fleet before narrowing.
    enabled: enabled && !orgLoading,
    // Poll every 10 seconds — but a 403 is permanent for this session, so
    // don't keep hitting a forbidden endpoint.
    refetchInterval: (query) =>
      isAgentsForbidden(query.state.error) ? false : 10000,
    // Keep the rows on screen while another search, page or set of hosts
    // loads, but never those of another organization.
    placeholderData: (previous, query) =>
      (query?.queryKey[1] as { orgId: string | null } | undefined)?.orgId ===
      (organizationId ?? null)
        ? previous
        : undefined,
    retry: (failureCount, error) =>
      !isAgentsForbidden(error) && failureCount < 1,
  });
}

export function useAgent(id: string) {
  return useQuery({
    queryKey: ["agents", id],
    queryFn: ({ signal }) => agentsApi.get(id, signal),
    enabled: !!id,
  });
}

// Assigns an agent self-update. The request resolves as soon as the assignment
// is durable (202) — the download, install and restart happen afterwards, and
// show up as `updateDesiredVersion` on the refetched agent.
export function useUpdateAgent() {
  return useInvalidatingMutation(
    ({ id, ...options }: { id: string } & AgentUpdateRequest) =>
      agentsApi.update(id, options),
    ({ id }) => [["agents"], ["agents", id]],
  );
}

// Withdraws an agent's update assignment (STR-145).
export function useCancelAgentUpdate() {
  return useInvalidatingMutation(
    ({ id }: { id: string }) => agentsApi.cancelUpdate(id),
    ({ id }) => [["agents"], ["agents", id]],
  );
}

// Toggles declarative auto-update enrollment (issue #434).
export function usePatchAgent() {
  return useInvalidatingMutation(
    ({ id, autoUpdate }: { id: string; autoUpdate: boolean }) =>
      agentsApi.patch(id, { autoUpdate }),
    ({ id }) => [["agents"], ["agents", id]],
  );
}

// Finishes a node's re-identification (STR-98): re-points the workloads this
// agent reports holding off the agent record they are still placed on.
export function useAdoptAgentWorkloads() {
  return useInvalidatingMutation(
    ({ id, fromAgentId }: { id: string; fromAgentId: string }) =>
      agentsApi.adoptWorkloads(id, fromAgentId),
    ({ id }) => [["agents"], ["agents", id], ["vms"]],
  );
}

// The control plane saves the change first and closes the agent's connection
// second. For an unreachable agent it can't confirm the second part, and says so
// in the response. The agent may still be connected then, which the operator has
// to know.
function warnIfDisconnectUnconfirmed(
  result: AgentDisconnectUnconfirmed | undefined
): void {
  if (!result) return;
  toast.warning("Strato couldn't confirm that the agent disconnected", {
    description:
      "The change is saved. If the host is still running, stop the agent there.",
  });
}

export function useForceAgentOffline() {
  return useInvalidatingMutation(
    async (id: string) =>
      warnIfDisconnectUnconfirmed(await agentsApi.forceOffline(id)),
    (id) => [["agents"], ["agents", id]],
  );
}

export function useRemoveAgent() {
  return useInvalidatingMutation(
    async ({ id, skipSpireDeprovision }: { id: string; skipSpireDeprovision: boolean }) =>
      warnIfDisconnectUnconfirmed(
        await agentsApi.deregister(id, skipSpireDeprovision)
      ),
    () => [["agents"], ["agent-enrollments"]],
  );
}

export function useResumeAgent() {
  return useInvalidatingMutation(
    (id: string) => agentsApi.resume(id),
    (id) => [["agents"], ["agents", id]],
  );
}

export function useCordonAgent() {
  return useInvalidatingMutation(
    ({ id, cordoned }: { id: string; cordoned: boolean }) =>
      cordoned ? agentsApi.cordon(id) : agentsApi.uncordon(id),
    ({ id }) => [["agents"], ["agent-drain", id]],
  );
}

/** What emptying a host would do, or how far it has got. */
export function useAgentDrain(id: string, enabled: boolean) {
  return useQuery({
    queryKey: ["agent-drain", id],
    queryFn: ({ signal }) => agentsApi.getDrain(id, signal),
    enabled,
    // Moves that had started go on after the drain was stopped.
    refetchInterval: ({ state }) =>
      state.data?.status === "running" ||
      state.data?.workloads.some(({ outcome }) => outcome === "moving")
        ? 3000
        : 15_000,
  });
}

export function useDrainAgent() {
  return useInvalidatingMutation(
    (id: string) => agentsApi.drain(id),
    (id) => [["agents"], ["agent-drain", id], ["vms"]],
  );
}

export function useStopAgentDrain() {
  return useInvalidatingMutation(
    (id: string) => agentsApi.stopDrain(id),
    (id) => [["agents"], ["agent-drain", id]],
  );
}

export function useRenewAgentCredentials() {
  return useMutation({
    mutationFn: (id: string) => agentsApi.renewCredentials(id),
  });
}

export function useAgentEnrollments(organizationId: string | undefined) {
  return useQuery({
    queryKey: ["agent-enrollments", { orgId: organizationId ?? null }],
    queryFn: ({ signal }) => agentsApi.listEnrollments(organizationId!, signal),
    enabled: !!organizationId,
    // A host redeeming its enrollment moves it out of this list.
    refetchInterval: 10_000,
  });
}

export function useInvalidateAgents() {
  const queryClient = useQueryClient();
  return () => {
    queryClient.invalidateQueries({ queryKey: ["agents"] });
    queryClient.invalidateQueries({ queryKey: ["agent-enrollments"] });
  };
}
