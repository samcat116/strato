import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { renderHook } from "@testing-library/react";
import type { PropsWithChildren } from "react";
import { toast } from "sonner";
import { afterEach, describe, expect, it, vi } from "vitest";

import { agentsApi } from "@/lib/api/agents";
import { ApiError } from "@/lib/api/client";
import type { Agent } from "@/types/api";
import { useForceAgentOffline, useRemoveAgent } from "./use-agents";

vi.mock("@/providers", () => ({ useOrganization: vi.fn() }));
vi.mock("sonner", () => ({ toast: { warning: vi.fn() } }));

const unconfirmed = new ApiError(503, "Socket teardown was not acknowledged");

function wrapper({ children }: PropsWithChildren) {
  return (
    <QueryClientProvider client={new QueryClient()}>
      {children}
    </QueryClientProvider>
  );
}

afterEach(() => {
  vi.restoreAllMocks();
  vi.mocked(toast.warning).mockClear();
});

describe("agent changes whose disconnect was not confirmed", () => {
  it("counts a removal as done when the agent is gone", async () => {
    vi.spyOn(agentsApi, "deregister").mockRejectedValue(unconfirmed);
    vi.spyOn(agentsApi, "get").mockRejectedValue(new ApiError(404, "Not found"));
    const { result } = renderHook(() => useRemoveAgent(), { wrapper });

    await expect(
      result.current.mutateAsync({ id: "a", skipSpireDeprovision: false })
    ).resolves.toBeUndefined();
  });

  it("reports the failure when the agent is still there", async () => {
    vi.spyOn(agentsApi, "deregister").mockRejectedValue(unconfirmed);
    vi.spyOn(agentsApi, "get").mockResolvedValue({ id: "a" } as Agent);
    const { result } = renderHook(() => useRemoveAgent(), { wrapper });

    await expect(
      result.current.mutateAsync({ id: "a", skipSpireDeprovision: false })
    ).rejects.toBe(unconfirmed);
  });

  it("counts force-offline as done, with a warning, when the hold is in place", async () => {
    vi.spyOn(agentsApi, "forceOffline").mockRejectedValue(unconfirmed);
    vi.spyOn(agentsApi, "get").mockResolvedValue({
      administrativelyOffline: true,
    } as Agent);
    const { result } = renderHook(() => useForceAgentOffline(), { wrapper });

    await expect(result.current.mutateAsync("a")).resolves.toBeUndefined();
    expect(toast.warning).toHaveBeenCalledWith(
      expect.stringContaining("couldn't confirm"),
      expect.anything()
    );
  });

  it("reports the original failure when the follow-up lookup fails too", async () => {
    vi.spyOn(agentsApi, "forceOffline").mockRejectedValue(unconfirmed);
    vi.spyOn(agentsApi, "get").mockRejectedValue(new ApiError(500, "Database down"));
    const { result } = renderHook(() => useForceAgentOffline(), { wrapper });

    await expect(result.current.mutateAsync("a")).rejects.toBe(unconfirmed);
    expect(toast.warning).not.toHaveBeenCalled();
  });
});
