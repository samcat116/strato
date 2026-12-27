import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, cleanup, render } from "@testing-library/react";
import { toast } from "sonner";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { operationsApi } from "@/lib/api/operations";
import { useMutationsStore, type WatchedMutation } from "@/lib/stores/mutations-store";
import type { Operation } from "@/types/api";
import { MutationWatcher } from "./mutation-watcher";

vi.mock("@/lib/api/operations", () => ({ operationsApi: { get: vi.fn() } }));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

const get = vi.mocked(operationsApi.get);
const start: WatchedMutation = {
  mutationId: "start-1",
  resourceKind: "virtual_machine",
  resourceId: "vm-1",
  kind: "boot",
  resourceName: "web",
};
const answer = (status: Operation["status"], error?: string) =>
  ({ id: "start-1", status, error }) as Operation;

describe("MutationWatcher", () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.clearAllMocks();
    useMutationsStore.setState({ watched: { "start-1": start } });
    render(
      <QueryClientProvider client={new QueryClient()}>
        <MutationWatcher />
      </QueryClientProvider>
    );
  });
  afterEach(() => {
    cleanup();
    vi.useRealTimers();
  });
  const poll = () => act(() => vi.advanceTimersByTimeAsync(2000));

  it("reports a failed start with the recorded reason", async () => {
    get.mockResolvedValueOnce(answer("pending")).mockResolvedValueOnce(answer("failed", "no bootable device"));
    await poll();
    expect(toast.error).not.toHaveBeenCalled();
    await poll();
    expect(get).toHaveBeenCalledWith("start-1");
    expect(toast.error).toHaveBeenCalledWith("Failed to start web: no bootable device");
    expect(toast.success).not.toHaveBeenCalled();
    expect(useMutationsStore.getState().watched).toEqual({});
  });

  it("never reports a failure without a reason as a success", async () => {
    get.mockResolvedValueOnce(answer("failed"));
    await poll();
    expect(toast.error).toHaveBeenCalledWith("Failed to start web");
    expect(toast.success).not.toHaveBeenCalled();
  });

  it("reports a start that succeeded", async () => {
    get.mockResolvedValueOnce(answer("succeeded"));
    await poll();
    expect(toast.success).toHaveBeenCalledWith("Started web");
    expect(toast.error).not.toHaveBeenCalled();
  });
});
