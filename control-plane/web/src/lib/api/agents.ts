// Agent API endpoints

import type { components } from "@/types/openapi";
import { api } from "./client";
import { listAllCursorPages, listAllPages } from "./pagination";
import type {
  AdoptWorkloadsResult,
  Agent,
  AgentDisconnectUnconfirmed,
  AgentDrain,
  AgentEnrollment,
  AgentEnrollmentListItem,
  AgentUpdateResult,
  CreateAgentEnrollmentRequest,
} from "@/types/api";

export type AgentUpdateRequest = components["schemas"]["AgentUpdateRequest"];

export const agentsApi = {
  list(organizationId?: string, signal?: AbortSignal): Promise<Agent[]> {
    return listAllCursorPages<Agent>(
      "/api/agents",
      organizationId ? { organization_id: organizationId } : {}, signal
    );
  },

  page(organizationId: string | undefined, cursor: string, query: string, filters: string[], signal?: AbortSignal) {
    const params = new URLSearchParams({ limit: "25", cursor });
    if (organizationId) params.set("organization_id", organizationId);
    if (query.trim()) params.set("q", query.trim());
    for (const filter of filters) params.append("filter", filter);
    return api.get<components["schemas"]["AgentListPage"]>(`/api/agents?${params}`, undefined, signal);
  },

  overview(organizationId: string | undefined, hosts: string[], signal?: AbortSignal) {
    const params: Record<string, string> = {};
    if (organizationId) params.organization_id = organizationId;
    if (hosts.length) params.hosts = hosts.join("|");
    return api.get<components["schemas"]["AgentOverview"]>("/api/agents/reports/overview", params, signal);
  },

  get(id: string, signal?: AbortSignal): Promise<Agent> {
    return api.get<Agent>(`/api/agents/${id}`, undefined, signal);
  },

  // Assigns the target version as desired state and returns 202 immediately
  // (STR-145). The agent converges on its next sync; watch
  // `updateDesiredVersion` / `updateBlockedReason` / `updateFailureReason` on
  // the agent for progress.
  update(id: string, options?: AgentUpdateRequest): Promise<AgentUpdateResult> {
    return api.post<AgentUpdateResult>(`/api/agents/${id}/actions/update`, options ?? {});
  },

  // Withdraws an update assignment (rollout's or an operator's). Works while
  // the agent is offline, which is when a stuck update usually needs clearing.
  cancelUpdate(id: string): Promise<Agent> {
    return api.delete<Agent>(`/api/agents/${id}/actions/update`);
  },

  patch(id: string, data: { autoUpdate?: boolean }): Promise<Agent> {
    return api.patch<Agent>(`/api/agents/${id}`, data);
  },

  forceOffline(id: string): Promise<AgentDisconnectUnconfirmed | undefined> {
    return api.post<AgentDisconnectUnconfirmed | undefined>(`/api/agents/${id}/actions/force-offline`);
  },

  // Releases the hold force-offline leaves behind. The agent shows as online
  // once it next reports in, not when this returns.
  resume(id: string): Promise<void> {
    return api.post<void>(`/api/agents/${id}/actions/resume`);
  },

  // Stops new work from being placed on the host. What runs there goes on.
  cordon(id: string): Promise<void> {
    return api.post<void>(`/api/agents/${id}/actions/cordon`);
  },

  // Takes new work again, and ends a drain.
  uncordon(id: string): Promise<void> {
    return api.post<void>(`/api/agents/${id}/actions/uncordon`);
  },

  // What emptying the host would do, or how far it has got.
  getDrain(id: string, signal?: AbortSignal): Promise<AgentDrain> {
    return api.get<AgentDrain>(`/api/agents/${id}/drain`, undefined, signal);
  },

  drain(id: string): Promise<AgentDrain> {
    return api.post<AgentDrain>(`/api/agents/${id}/actions/drain`);
  },

  stopDrain(id: string): Promise<AgentDrain> {
    return api.delete<AgentDrain>(`/api/agents/${id}/actions/drain`);
  },

  // For a registered node whose SPIRE identity has expired. Returns a command
  // to run on it; the agent record and its placements are kept.
  renewCredentials(id: string): Promise<AgentEnrollment> {
    return api.post<AgentEnrollment>(`/api/agents/${id}/actions/renew-credentials`);
  },

  // Fails closed with a 503 while the node's SPIRE identity can't be revoked;
  // `skipSpireDeprovision` acknowledges it was removed by hand.
  deregister(
    id: string,
    skipSpireDeprovision = false
  ): Promise<AgentDisconnectUnconfirmed | undefined> {
    return api.delete<AgentDisconnectUnconfirmed | undefined>(
      `/api/agents/${id}${skipSpireDeprovision ? "?skipSpireDeprovision=true" : ""}`
    );
  },

  // Moves the workloads this agent is demonstrably running off the agent
  // record they are still placed on (STR-98).
  adoptWorkloads(id: string, fromAgentId: string): Promise<AdoptWorkloadsResult> {
    return api.post<AdoptWorkloadsResult>(`/api/agents/${id}/actions/adopt-workloads`, {
      fromAgentId,
    });
  },

  // SPIFFE/SPIRE enrollments — the only agent enrollment path.
  listEnrollments(
    organizationId: string, signal?: AbortSignal
  ): Promise<AgentEnrollmentListItem[]> {
    return listAllPages<AgentEnrollmentListItem>(
      "/api/agent-enrollments", { organization_id: organizationId }, signal
    );
  },

  revokeEnrollment(id: string, skipSpireDeprovision = false): Promise<void> {
    return api.delete<void>(
      `/api/agent-enrollments/${id}${skipSpireDeprovision ? "?skipSpireDeprovision=true" : ""}`
    );
  },

  createEnrollment(data: CreateAgentEnrollmentRequest): Promise<AgentEnrollment> {
    return api.post<AgentEnrollment>("/api/agent-enrollments", data);
  },
};
