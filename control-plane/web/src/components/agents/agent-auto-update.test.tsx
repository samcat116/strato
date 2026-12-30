import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { Agent } from "@/types/api";
import { AgentAutoUpdate } from "./agent-auto-update";

const mutation = () => ({ mutateAsync: vi.fn(), isPending: false });
vi.mock("@/lib/hooks", () => ({ useCancelAgentUpdate: () => mutation(), usePatchAgent: () => mutation() }));

function text(agent: Partial<Agent>) {
  cleanup();
  render(
    <AgentAutoUpdate
      agent={{ version: "v0.1.7", updateDesiredVersion: "v0.1.8", autoUpdate: true, ...agent } as Agent}
    />,
  );
  return document.body.textContent;
}

describe("AgentAutoUpdate", () => {
  afterEach(cleanup);

  it("tells an update from the checks after it", () => {
    expect(text({})).toContain("Updating to v0.1.8");
    expect(text({ version: "0.1.8" })).toContain("Checking v0.1.8 and this host's setup");
    text({ updateDesiredVersion: undefined });
    expect(screen.queryByRole("button", { name: "Cancel" })).toBeNull();
  });

  it("says how to go on after a failure", () => {
    const updateFailureReason = "couldn't set this host up: Alloy is down";
    expect(text({ updateFailureReason })).toContain("retry with Update");
    expect(text({ updateFailureReason, version: "v0.1.8" })).toContain(
      "Alloy is down. Once that is fixed, cancel this, and Strato tries again.",
    );
  });
});
