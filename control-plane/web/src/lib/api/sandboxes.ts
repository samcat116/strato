// Sandbox API endpoints (backend issue #413).

import { api, apiClient } from "./client";
import { listAllPages } from "./pagination";
import { buildLogQueryString } from "./logs";
import type { components } from "@/types/openapi";
import { operationsApi } from "./operations";
import type {
  Sandbox,
  CreateSandboxRequest,
  SandboxExecRequest,
  SandboxExecSession,
  SandboxLogEntry,
  SandboxPreview,
  SandboxPreviewSettings,
  SandboxLogsQueryParams,
  AcceptedMutation,
  SandboxSnapshot,
  CreateSandboxSnapshotRequest,
  ForkSandboxSnapshotRequest,
  SandboxSnapshotArtifactKind,
  UpdateSandboxRequest,
} from "@/types/api";

// Like VMs, sandbox lifecycle mutations are asynchronous: the server responds
// 202 Accepted with the sandbox, the generation it has to converge on, and the
// mutation's id (backend STR-147), which MutationWatcher follows with
// operationsApi.get(mutationId). Sandboxes have no pause/resume or console
// endpoints; restart rides the desired-state sync, so unlike a VM's it is a
// generation-backed mutation too.
export const sandboxesApi = {
  list(organizationId?: string, signal?: AbortSignal): Promise<Sandbox[]> {
    return listAllPages<Sandbox>(
      "/api/sandboxes",
      organizationId ? { organization_id: organizationId } : {}, signal
    );
  },

  get(id: string, signal?: AbortSignal): Promise<Sandbox> {
    return api.get<Sandbox>(`/api/sandboxes/${id}`, undefined, signal);
  },

  create(data: CreateSandboxRequest, idempotencyKey?: string): Promise<AcceptedMutation<Sandbox>> {
    return api.post<AcceptedMutation<Sandbox>>(
      "/api/sandboxes", data, undefined, idempotencyKey
    );
  },

  update(id: string, data: UpdateSandboxRequest): Promise<Sandbox> {
    return api.put<Sandbox>(`/api/sandboxes/${id}`, data);
  },

  delete(id: string, idempotencyKey?: string): Promise<AcceptedMutation<Sandbox>> {
    return api.delete<AcceptedMutation<Sandbox>>(
      `/api/sandboxes/${id}`, undefined, idempotencyKey
    );
  },

  start(id: string, idempotencyKey?: string): Promise<AcceptedMutation<Sandbox>> {
    return api.post<AcceptedMutation<Sandbox>>(
      `/api/sandboxes/${id}/start`, undefined, undefined, idempotencyKey
    );
  },

  stop(id: string, idempotencyKey?: string): Promise<AcceptedMutation<Sandbox>> {
    return api.post<AcceptedMutation<Sandbox>>(
      `/api/sandboxes/${id}/stop`, undefined, undefined, idempotencyKey
    );
  },

  restart(id: string, idempotencyKey?: string): Promise<AcceptedMutation<Sandbox>> {
    return api.post<AcceptedMutation<Sandbox>>(
      `/api/sandboxes/${id}/restart`, undefined, undefined, idempotencyKey
    );
  },

  listSnapshots(id: string, signal?: AbortSignal): Promise<SandboxSnapshot[]> {
    return listAllPages<SandboxSnapshot>(`/api/sandboxes/${id}/snapshots`, {}, signal);
  },

  createSnapshot(
    id: string,
    data?: CreateSandboxSnapshotRequest,
    idempotencyKey?: string
  ): Promise<AcceptedMutation<SandboxSnapshot>> {
    return api.post<AcceptedMutation<SandboxSnapshot>>(
      `/api/sandboxes/${id}/snapshots`,
      data ?? {},
      undefined,
      idempotencyKey
    );
  },

  deleteSnapshot(
    id: string,
    snapshotId: string,
    idempotencyKey?: string
  ): Promise<AcceptedMutation<SandboxSnapshot>> {
    return api.delete<AcceptedMutation<SandboxSnapshot>>(
      `/api/sandboxes/${id}/snapshots/${snapshotId}`, undefined, idempotencyKey
    );
  },

  // Rewinds the sandbox itself, unlike a fork, so the 202 carries the sandbox.
  restoreSnapshot(
    id: string,
    snapshotId: string,
    idempotencyKey?: string
  ): Promise<AcceptedMutation<Sandbox>> {
    return api.post<AcceptedMutation<Sandbox>>(
      `/api/sandboxes/${id}/snapshots/${snapshotId}/restore`,
      undefined,
      undefined,
      idempotencyKey
    );
  },

  // Creates several sandboxes from one snapshot, all of them or none (backend
  // STR-321). Each comes back like a create's 202, to be watched on its own.
  async forkSnapshot(
    id: string,
    snapshotId: string,
    data: ForkSandboxSnapshotRequest,
    idempotencyKey?: string
  ): Promise<AcceptedMutation<Sandbox>[]> {
    const { forks } = await api.post<{ forks: AcceptedMutation<Sandbox>[] }>(
      `/api/sandboxes/${id}/snapshots/${snapshotId}/fork`,
      data,
      undefined,
      idempotencyKey
    );
    return forks;
  },

  // Records that a snapshot's artifacts should also exist in control-plane
  // object storage (issue #428), making it durable against agent loss and
  // eligible for cross-agent restore/fork. A placement fact rather than a
  // command since STR-150: the owning agent converges by uploading, and the
  // snapshot stays unconverged until every artifact has landed.
  exportSnapshot(
    id: string,
    snapshotId: string,
    idempotencyKey?: string
  ): Promise<AcceptedMutation<SandboxSnapshot>> {
    return api.post<AcceptedMutation<SandboxSnapshot>>(
      `/api/sandboxes/${id}/snapshots/${snapshotId}/export`,
      undefined,
      undefined,
      idempotencyKey
    );
  },

  previewSettings(signal?: AbortSignal): Promise<SandboxPreviewSettings> {
    return api.get<SandboxPreviewSettings>("/api/sandbox-previews", undefined, signal);
  },

  // The returned `url` works for a minute, so follow it at once.
  openPreview(id: string, port: number, path: string): Promise<SandboxPreview> {
    return api.post<SandboxPreview>(`/api/sandboxes/${encodeURIComponent(id)}/ports/${port}/preview`, { path });
  },

  // Starts a browser download of one of an exported snapshot's files (backend
  // STR-400). They run to gigabytes, so the browser streams the file itself.
  // It can't show why a download was refused, so ask for one byte first and
  // let a refusal surface like any other API error.
  async downloadSnapshotArtifact(
    id: string,
    snapshotId: string,
    kind: SandboxSnapshotArtifactKind
  ): Promise<void> {
    const url = `/api/sandboxes/${id}/snapshots/${snapshotId}/artifacts/${kind}`;
    await apiClient<void>(url, {
      headers: { Range: "bytes=0-0" },
      discardBody: true,
    });
    const link = document.createElement("a");
    link.href = url;
    link.download = "";
    document.body.append(link);
    link.click();
    link.remove();
  },

  // Creates a pending exec session (201). Attach to the returned
  // `websocketPath` before `expiresAt` to actually start the process.
  async exec(id: string, body: SandboxExecRequest): Promise<SandboxExecSession> {
    const result = await api.post<SandboxExecSession | AcceptedMutation<Sandbox>>(
      `/api/sandboxes/${id}/exec`, body
    );
    if ("websocketPath" in result) return result;
    await waitForWake(id, result);
    const session = await api.post<SandboxExecSession | AcceptedMutation<Sandbox>>(
      `/api/sandboxes/${id}/exec`, body
    );
    if ("websocketPath" in session) return session;
    throw new Error("Sandbox suspended again before exec admission; retry");
  },

  async runCommand(id: string, body: components["schemas"]["GuestExecRunRequest"]) {
    // Only a 202 wake means the command was never dispatched. Never replay
    // after a transport failure or timeout.
    const submit = () => api.post<components["schemas"]["GuestExecRunResult"] | AcceptedMutation<Sandbox>>(
      `/api/sandboxes/${id}/exec/run`, body
    );
    const first = await submit();
    if ("sessionId" in first) return first;
    await waitForWake(id, first);
    const second = await submit();
    if ("sessionId" in second) return second;
    throw new Error("Sandbox suspended again before command admission");
  },

  getLogs(
    id: string,
    params?: SandboxLogsQueryParams,
    signal?: AbortSignal
  ): Promise<SandboxLogEntry[]> {
    return api.get<SandboxLogEntry[]>(
      `/api/sandboxes/${id}/logs${buildLogQueryString(params)}`, undefined, signal
    );
  },
};

async function waitForWake(id: string, result: AcceptedMutation<Sandbox>) {
  const deadline = Date.now() + 30_000;
  while (Date.now() < deadline) {
    await new Promise((resolve) => setTimeout(resolve, 100));
    const sandbox = await api.get<Sandbox>(`/api/sandboxes/${id}`);
    const restoreFailed = "Sandbox restore failed; retry after recovery";
    if (sandbox.conditions.degraded?.sinceGeneration === result.targetGeneration) {
      throw new Error(restoreFailed);
    }
    if (sandbox.conditions.targetGeneration !== result.targetGeneration) {
      // A failed wake moves the target too, and the sandbox soon forgets why.
      const wake = await operationsApi.get(result.mutationId);
      if (wake.status === "failed") throw new Error(restoreFailed);
      throw new Error("Sandbox wake was superseded by another mutation");
    }
    if (sandbox.conditions.converged && sandbox.status === "Running") {
      return;
    }
  }
  throw new Error("Sandbox restore is still pending; retry exec when running");
}
