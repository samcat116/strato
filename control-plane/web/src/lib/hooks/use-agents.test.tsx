import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { act, renderHook, waitFor } from "@testing-library/react";
import type { PropsWithChildren } from "react";
import { toast } from "sonner";
import { afterEach, describe, expect, it, vi } from "vitest";

import { agentsApi } from "@/lib/api/agents";
import { ApiError } from "@/lib/api/client";
import type { AgentDisconnectUnconfirmed } from "@/types/api";
import { useOrganization } from "@/providers";
import { useAgentPage, useForceAgentOffline, useRemoveAgent } from "./use-agents";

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

it("polls only the active agent page and waits for the organization", async () => {
  vi.useFakeTimers();
  const client = new QueryClient();
  const page = vi.spyOn(agentsApi, "page").mockResolvedValue({
    items: [], limit: 25, nextCursor: "more",
  });
  const all = vi.spyOn(agentsApi, "list").mockResolvedValue([]);
  const org = vi.mocked(useOrganization);
  const context = { currentOrg: { id: "east" }, isLoading: true };
  org.mockImplementation(() => context as ReturnType<typeof useOrganization>);
  const view = renderHook(
    (cursor) => useAgentPage(cursor, "edge", ["label:zone=a"]),
    {
      initialProps: "",
      wrapper: ({ children }) => <QueryClientProvider client={client}>{children}</QueryClientProvider>,
    }
  );
  try {
    expect(page).not.toHaveBeenCalled();
    context.isLoading = false;
    view.rerender("");
    await act(async () => { await vi.advanceTimersByTimeAsync(10_000); });
    view.rerender("more");
    await act(async () => { await vi.advanceTimersByTimeAsync(10_000); });
    expect(page.mock.calls.map(([id, cursor]) => [id, cursor])).toEqual([
      ["east", ""], ["east", ""], ["east", "more"], ["east", "more"],
    ]);
    expect(all).not.toHaveBeenCalled();
  } finally {
    view.unmount();
    client.clear();
    org.mockReset();
    vi.useRealTimers();
  }
});

it("keeps the shown agents while another search loads, but not those of another organization", async () => {
  const client = new QueryClient();
  let answer: (page: Awaited<ReturnType<typeof agentsApi.page>>) => void = () => {};
  vi.spyOn(agentsApi, "page").mockImplementation(
    () => new Promise((resolve) => { answer = resolve; })
  );
  const context = { currentOrg: { id: "east" }, isLoading: false };
  vi.mocked(useOrganization).mockImplementation(
    () => context as ReturnType<typeof useOrganization>
  );
  const view = renderHook((query) => useAgentPage("", query, []), {
    initialProps: "",
    wrapper: ({ children }) => <QueryClientProvider client={client}>{children}</QueryClientProvider>,
  });
  try {
    const east = { items: [], limit: 25, nextCursor: "east" };
    await act(async () => answer(east));
    await waitFor(() => expect(view.result.current.data).toEqual(east));

    view.rerender("edge");
    expect(view.result.current.isPlaceholderData).toBe(true);
    expect(view.result.current.data).toEqual(east);

    context.currentOrg = { id: "west" };
    view.rerender("edge");
    expect(view.result.current.data).toBeUndefined();
  } finally {
    view.unmount();
    client.clear();
    vi.mocked(useOrganization).mockReset();
  }
});
