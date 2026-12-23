import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Agent } from "@/types/api";
import { AgentRenewCredentialsAction } from "./agent-renew-credentials-action";

const mocks = vi.hoisted(() => ({ renew: vi.fn(), manage: true }));

vi.mock("@/lib/hooks", async () => {
  const { useMutation } = await import("@tanstack/react-query");
  return {
    usePermissions: () => ({ permissions: { manage: mocks.manage } }),
    useRenewAgentCredentials: () => useMutation({ mutationFn: mocks.renew }),
  };
});

const offline = { id: "node-1", name: "hv-01", isOnline: false } as Agent;
const command = "curl install | sudo bash -s -- 'enroll_v1_x' --renew-credentials";

function ui(agent: Agent) {
  return (
    <QueryClientProvider client={client}>
      <AgentRenewCredentialsAction agent={agent} />
    </QueryClientProvider>
  );
}
let client: QueryClient;

describe("AgentRenewCredentialsAction", () => {
  beforeEach(() => {
    client = new QueryClient();
    mocks.manage = true;
    mocks.renew.mockReset();
    mocks.renew.mockResolvedValue({
      bootstrapCommand: command,
      expiresAt: "2026-12-23T18:00:00Z",
    });
  });
  afterEach(cleanup);

  it("shows the command, and keeps it when the agent comes online", async () => {
    const { rerender } = render(ui(offline));

    fireEvent.click(screen.getByRole("button", { name: "Renew Credentials" }));
    expect(mocks.renew).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole("button", { name: "Get Command" }));
    expect(await screen.findByText(command)).toBeVisible();
    expect(mocks.renew.mock.calls[0][0]).toBe("node-1");

    rerender(ui({ ...offline, isOnline: true }));
    expect(screen.getByText(command)).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "Done" }));
    expect(screen.queryByText(command)).toBeNull();
    expect(screen.queryByRole("button", { name: "Renew Credentials" })).toBeNull();
  });

  it("asks for a new command each time it is opened", async () => {
    render(ui(offline));
    fireEvent.click(screen.getByRole("button", { name: "Renew Credentials" }));
    fireEvent.click(screen.getByRole("button", { name: "Get Command" }));
    await screen.findByText(command);
    fireEvent.click(screen.getByRole("button", { name: "Done" }));

    fireEvent.click(screen.getByRole("button", { name: "Renew Credentials" }));
    expect(screen.queryByText(command)).toBeNull();
    expect(screen.getByRole("button", { name: "Get Command" })).toBeEnabled();
  });

  it("is hidden for an online agent and without permission", () => {
    const { rerender, container } = render(ui({ ...offline, isOnline: true }));
    expect(container).toBeEmptyDOMElement();
    mocks.manage = false;
    rerender(ui(offline));
    expect(container).toBeEmptyDOMElement();
  });
});
