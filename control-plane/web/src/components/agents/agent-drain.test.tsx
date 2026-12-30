import { cleanup, fireEvent, render, screen, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Agent, AgentDrain, AgentDrainWorkload } from "@/types/api";
import { AgentDrainAction } from "./agent-drain-action";
import { AgentDrainNotice } from "./agent-drain-notice";

const mocks = vi.hoisted(() => ({
  drain: undefined as unknown, manage: true,
  cordon: vi.fn(), start: vi.fn(), stop: vi.fn(),
}));

vi.mock("@/lib/hooks", () => ({
  usePermissions: () => ({ permissions: { manage: mocks.manage } }),
  useAgentDrain: () => ({ data: mocks.drain, error: null }),
  useCordonAgent: () => ({ mutate: mocks.cordon, isPending: false }),
  useDrainAgent: () => ({ mutate: mocks.start, isPending: false }),
  useStopAgentDrain: () => ({ mutate: mocks.stop, isPending: false }),
}));

const host = { id: "node-1", name: "node-1", cordoned: false } as Agent;
const closed = { ...host, cordoned: true } as Agent;
const vm = (name: string, outcome: AgentDrainWorkload["outcome"], reason?: string): AgentDrainWorkload => ({
  kind: "virtual_machine", id: name, name, outcome, reason,
});
const drain = (status: AgentDrain["status"], ...workloads: AgentDrainWorkload[]): AgentDrain => ({
  agentId: host.id, cordoned: true, status, workloads,
});

beforeEach(() => {
  mocks.manage = true;
  mocks.drain = drain(undefined);
});
afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("Emptying a host", () => {
  const open = () => {
    render(<AgentDrainAction agent={host} />);
    fireEvent.click(screen.getByRole("button", { name: "Empty Host" }));
    return within(screen.getByRole("dialog"));
  };

  it("names what stays, and why, before it starts", () => {
    mocks.drain = drain(undefined, vm("web", "moves"), vm("db", "stays", "Its volume isn't in Ceph."), vm("old", "off"), {
      kind: "sandbox", id: "secret", outcome: "stays", reason: "Sandboxes cannot move to another host.",
    });
    const dialog = open();
    expect(dialog.getByText("1 VM will move to other hosts without stopping.")).toBeVisible();
    expect(dialog.getByText(/^1 VM and 1 sandbox will stay/)).toBeVisible();
    const stays = within(dialog.getByRole("list", { name: "Workloads that stay" }));
    expect(stays.getAllByRole("listitem")).toHaveLength(2);
    expect(stays.getByText("Its volume isn't in Ceph.")).toBeVisible();
    expect(stays.getByText("A sandbox you can't see")).toBeVisible();
    expect(mocks.start).not.toHaveBeenCalled();
    fireEvent.click(dialog.getByRole("button", { name: "Empty Host" }));
    expect(mocks.start).toHaveBeenCalledWith("node-1", expect.anything());
  });

  it("offers only to stop new work when nothing can move", () => {
    mocks.drain = drain(undefined, vm("db", "stays", "It has a TPM."));
    const dialog = open();
    expect(dialog.queryByRole("button", { name: "Empty Host" })).toBeNull();
    fireEvent.click(dialog.getByRole("button", { name: "Only Stop New Work" }));
    expect(mocks.cordon).toHaveBeenCalledWith({ id: "node-1", cordoned: true }, expect.anything());
  });

  it("can start while no other host can take the VMs yet", () => {
    mocks.drain = drain(undefined, vm("web", "waits", "No other host has room."));
    const dialog = open();
    expect(dialog.getByText("No VM can leave this host right now.")).toBeVisible();
    const waits = within(dialog.getByRole("list", { name: "Workloads that wait" }));
    expect(waits.getByText("No other host has room.")).toBeVisible();
    fireEvent.click(dialog.getByRole("button", { name: "Empty Host" }));
    expect(mocks.start).toHaveBeenCalledWith("node-1", expect.anything());
  });

  it("is not offered without permission, or for a host that is out of use", () => {
    const { rerender } = render(<AgentDrainAction agent={closed} />);
    expect(screen.queryByRole("button")).toBeNull();
    mocks.manage = false;
    rerender(<AgentDrainAction agent={host} />);
    expect(screen.queryByRole("button")).toBeNull();
  });
});

describe("A host out of use", () => {
  it("shows how far emptying has got, and can be stopped", () => {
    mocks.drain = drain("running", vm("a", "moved"), vm("b", "moving"), vm("c", "waits", "No other host has room."));
    render(<AgentDrainNotice agent={closed} />);
    expect(screen.getByRole("status")).toHaveTextContent("1 of 3 VMs have moved, 1 moving now.");
    expect(screen.getByText("No other host has room.")).toBeVisible();
    expect(screen.queryByRole("button", { name: "Empty Host" })).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Stop Emptying" }));
    expect(mocks.stop).toHaveBeenCalledWith("node-1", expect.anything());
  });

  it("goes back to work", () => {
    mocks.drain = drain("finished", vm("a", "moved"));
    render(<AgentDrainNotice agent={closed} />);
    expect(screen.getByText("This host is empty")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "Take New Work Again" }));
    expect(mocks.cordon).toHaveBeenCalledWith({ id: "node-1", cordoned: false }, expect.anything());
  });

  it("can be emptied after new work was stopped", () => {
    mocks.drain = drain(undefined, vm("a", "moves"));
    render(<AgentDrainNotice agent={closed} />);
    expect(screen.getByText("This host takes no new work")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "Empty Host" }));
    expect(mocks.start).toHaveBeenCalled();
  });

  it("can be emptied again while no other host can take a VM yet", () => {
    mocks.drain = drain("finished", vm("a", "waits", "No other host has room."), vm("b", "moves", "Its last move failed."));
    render(<AgentDrainNotice agent={closed} />);
    expect(screen.queryByText("This host is empty")).toBeNull();
    expect(screen.getByText("Not moved yet:")).toBeVisible();
    expect(screen.getByText("Its last move failed.")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "Empty Host" }));
    expect(mocks.start).toHaveBeenCalled();
  });

  it("only says so to those who can't manage it", () => {
    mocks.manage = false;
    mocks.drain = undefined;
    render(<AgentDrainNotice agent={closed} />);
    expect(screen.getByText("This host takes no new work")).toBeVisible();
    expect(screen.queryByRole("button")).toBeNull();
  });
});
