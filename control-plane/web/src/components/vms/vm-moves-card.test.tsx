import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { VM, VMMigration } from "@/types/api";
import { VMMovesCard } from "./vm-moves-card";

const mocks = vi.hoisted(() => ({
  moves: [] as VMMigration[],
  canMigrate: true,
  manage: true,
  migrate: vi.fn(),
  cancel: vi.fn(),
  invalidate: vi.fn(),
}));
vi.mock("@/lib/hooks", () => ({
  isMoveActive: (move: VMMigration) => !["succeeded", "failed", "cancelled"].includes(move.status),
  usePermissions: () => ({ permissions: { migrate: mocks.canMigrate, manage: mocks.manage } }),
  useVMMigrations: () => ({ data: mocks.moves, error: null }),
  useAgents: () => ({
    data: [
      { id: "a", name: "host-a", status: "online", siteId: "s1" },
      { id: "b", name: "host-b", status: "online", siteId: "s1" },
      { id: "c", name: "host-c", status: "offline", siteId: "s1" },
      { id: "d", name: "host-d", status: "online", siteId: "s2" },
    ],
  }),
  useMigrateVM: () => ({ mutateAsync: mocks.migrate, isPending: false }),
  useCancelVMMigration: () => ({ mutateAsync: mocks.cancel, isPending: false }),
  useInvalidateVMs: () => mocks.invalidate,
}));

const vm = {
  id: "vm-1", name: "Test VM", hypervisorType: "qemu", hypervisorId: "a", status: "Running",
} as VM;

function move(status: VMMigration["status"], extra: Partial<VMMigration> = {}): VMMigration {
  return { id: "m1", vmId: "vm-1", sourceAgentId: "a", targetAgentId: "b", status, ...extra };
}

describe("VM moves", () => {
  beforeEach(() => {
    mocks.moves = [];
    mocks.canMigrate = true;
    mocks.manage = true;
    vi.clearAllMocks();
  });
  afterEach(cleanup);

  it("offers the online hosts of the site and lets the scheduler choose by default", async () => {
    render(<VMMovesCard vm={vm} />);
    fireEvent.click(screen.getByRole("button", { name: "Move" }));
    expect(screen.getAllByRole("option").map((option) => option.textContent)).toEqual([
      "Choose automatically", "host-b",
    ]);
    const dialog = screen.getByRole("dialog");
    fireEvent.submit(dialog.querySelector("form")!);
    await waitFor(() => expect(mocks.migrate).toHaveBeenCalledWith(undefined));
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());

    fireEvent.click(screen.getByRole("button", { name: "Move" }));
    fireEvent.change(screen.getByLabelText("New host"), { target: { value: "b" } });
    fireEvent.submit(screen.getByRole("dialog").querySelector("form")!);
    await waitFor(() => expect(mocks.migrate).toHaveBeenLastCalledWith("b"));
  });

  it("shows a running move, offers to cancel it, and refetches the VM when it changes hosts", async () => {
    mocks.moves = [move("running", { remainingBytes: 1024 ** 3 })];
    const { rerender } = render(<VMMovesCard vm={vm} />);
    expect(screen.getByText(/of memory left to copy/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Move" })).toBeDisabled();
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
    await waitFor(() => expect(mocks.cancel).toHaveBeenCalledWith("m1"));
    expect(mocks.invalidate).not.toHaveBeenCalled();

    mocks.moves = [move("completing")];
    rerender(<VMMovesCard vm={vm} />);
    expect(mocks.invalidate).toHaveBeenCalledTimes(1);
    expect(screen.queryByRole("button", { name: "Cancel" })).not.toBeInTheDocument();
  });

  it("requires agent management and explicit confirmation for an offline target", async () => {
    mocks.moves = [move("cancelling", { targetAgentId:"c" })];
    mocks.manage=false;
    const {rerender}=render(<VMMovesCard vm={vm}/>);
    expect(screen.queryByText("Recover move")).toBeNull();
    mocks.manage=true;
    rerender(<VMMovesCard vm={vm}/>);
    fireEvent.click(screen.getByText("Recover move"));
    expect(screen.getByText("Recover on source")).toBeDisabled();
    fireEvent.change(screen.getByLabelText(/Enter the target/),{target:{value:"c"}});
    fireEvent.click(screen.getByText("Recover on source"));
    await waitFor(()=>expect(mocks.cancel).toHaveBeenCalledWith({migrationId:"m1",targetIsGone:true}));
  });

  it("explains a failure", () => {
    mocks.moves = [move("failed", { error: "the link broke" })];
    render(<VMMovesCard vm={vm} />);
    expect(screen.getByText("the link broke")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Move" })).toBeEnabled();
  });

  it("needs a running VM, and is absent where a move is impossible or not allowed", () => {
    const { rerender, container } = render(<VMMovesCard vm={{ ...vm, status: "Shutdown" }} />);
    expect(screen.getByRole("button", { name: "Move" })).toBeDisabled();
    rerender(<VMMovesCard vm={{ ...vm, hypervisorType: "firecracker" }} />);
    expect(container).toBeEmptyDOMElement();
    mocks.canMigrate = false;
    rerender(<VMMovesCard vm={vm} />);
    expect(container).toBeEmptyDOMElement();
  });
});
