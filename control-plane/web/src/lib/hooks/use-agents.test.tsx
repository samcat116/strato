import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { renderHook } from "@testing-library/react";
import type { PropsWithChildren } from "react";
import { toast } from "sonner";
import { afterEach, describe, expect, it, vi } from "vitest";

import { agentsApi } from "@/lib/api/agents";
import { ApiError } from "@/lib/api/client";
import type { AgentDisconnectUnconfirmed } from "@/types/api";
import { useForceAgentOffline, useRemoveAgent } from "./use-agents";

vi.mock("@/providers", () => ({ useOrganization: vi.fn() }));
vi.mock("sonner", () => ({ toast: { warning: vi.fn() } }));

const unconfirmed: AgentDisconnectUnconfirmed = {
  disconnectConfirmed: false,
  message: "The change is saved.",
};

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
  it("counts a removal as done, with a warning", async () => {
    vi.spyOn(agentsApi, "deregister").mockResolvedValue(unconfirmed);
    const { result } = renderHook(() => useRemoveAgent(), { wrapper });

    await expect(
      result.current.mutateAsync({ id: "a", skipSpireDeprovision: false })
    ).resolves.toBeUndefined();
    expect(toast.warning).toHaveBeenCalledWith(
      expect.stringContaining("couldn't confirm"),
      expect.anything()
    );
  });

  it("counts force-offline as done, with a warning", async () => {
    vi.spyOn(agentsApi, "forceOffline").mockResolvedValue(unconfirmed);
    const { result } = renderHook(() => useForceAgentOffline(), { wrapper });

    await expect(result.current.mutateAsync("a")).resolves.toBeUndefined();
    expect(toast.warning).toHaveBeenCalledWith(
      expect.stringContaining("couldn't confirm"),
      expect.anything()
    );
  });

  it("does not warn when the disconnect was confirmed", async () => {
    vi.spyOn(agentsApi, "forceOffline").mockResolvedValue(undefined);
    const { result } = renderHook(() => useForceAgentOffline(), { wrapper });

    await expect(result.current.mutateAsync("a")).resolves.toBeUndefined();
    expect(toast.warning).not.toHaveBeenCalled();
  });

  it("still reports a 503 as a failure", async () => {
    const unavailable = new ApiError(503, "SPIRE is not configured");
    vi.spyOn(agentsApi, "deregister").mockRejectedValue(unavailable);
    const { result } = renderHook(() => useRemoveAgent(), { wrapper });

    await expect(
      result.current.mutateAsync({ id: "a", skipSpireDeprovision: false })
    ).rejects.toBe(unavailable);
    expect(toast.warning).not.toHaveBeenCalled();
  });
});
