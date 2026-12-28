import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { toast } from "sonner";

import { SandboxActions } from "@/components/sandboxes/sandbox-actions";
import { VMActions } from "@/components/vms/vm-actions";
import { sandboxesApi } from "@/lib/api/sandboxes";
import { vmsApi } from "@/lib/api/vms";
import { useMutationsStore } from "@/lib/stores/mutations-store";
import type { ActionCheckItem, Sandbox, VM } from "@/types/api";

const checkPermissions = vi.hoisted(() => vi.fn((checks: ActionCheckItem[]) => ({
  permissions: Object.fromEntries(checks.map(({ key }) => [key, true])),
})));
vi.mock("@/lib/hooks/use-permissions", () => ({ usePermissions: checkPermissions }));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

afterEach(() => {
  cleanup();
  useMutationsStore.setState({ watched: {} });
  vi.clearAllMocks();
});

const vm = { id: "vm-1", name: "build", status: "Running" } as VM;
const sandbox = { id: "sb-1", name: "job", status: "Error" } as Sandbox;

async function openMenu() {
  fireEvent.keyDown(screen.getByRole("button", { name: /More actions/ }), { key: "Enter" });
  return within(await screen.findByRole("menu"));
}

describe("VMActions", () => {
  it("allows recovery from Error without offering Stop", async () => {
    render(<VMActions vm={{ ...vm, status: "Error" }} />);
    expect(screen.getByRole("button", { name: "Start build" })).toBeEnabled();
    expect(screen.queryByRole("button", { name: "Stop build" })).toBeNull();
    const menu = await openMenu();
    expect(menu.queryByText("Stop")).toBeNull();
    expect(menu.getByText("Restart")).toHaveAttribute("aria-disabled", "true");
  });

  it.each(["Running", "Paused"] as const)("offers the right VM controls for %s", async (status) => {
    render(<VMActions vm={{ ...vm, status }} />);
    expect(checkPermissions).toHaveBeenCalledWith(
      ["start", "stop", "restart", "pause", "resume", "delete"].map((key) => ({
        key, action: `vm:${key}`, node: { type: "virtual_machine", id: vm.id },
      }))
    );
    const menu = await openMenu();
    expect(menu.getAllByRole("menuitem").map((item) => item.textContent)).toEqual([
      "Stop", "Restart", status === "Running" ? "Pause" : "Resume", "Delete",
    ]);
  });

  it("retries a lost pause response with the same key and only watches acceptance", async () => {
    const pause = vi.spyOn(vmsApi, "pause")
      .mockRejectedValueOnce(new Error("Connection lost"))
      .mockResolvedValueOnce({ resource: vm, targetGeneration: 2, mutationId: "pause-vm" });
    const complete = vi.fn();
    render(<VMActions vm={vm} onActionComplete={complete} />);
    fireEvent.click((await openMenu()).getByText("Pause"));
    await waitFor(() => expect(toast.error).toHaveBeenCalledOnce());
    expect(complete).not.toHaveBeenCalled();
    expect(useMutationsStore.getState().watched).toEqual({});

    fireEvent.click((await openMenu()).getByText("Pause"));
    await waitFor(() => expect(complete).toHaveBeenCalledOnce());
    expect(pause).toHaveBeenCalledTimes(2);
    expect(pause.mock.calls[0]).toEqual([vm.id, expect.any(String)]);
    expect(pause.mock.calls[1]).toEqual(pause.mock.calls[0]);
    expect(useMutationsStore.getState().watched["pause-vm"].kind).toBe("pause");
  });

  it("uses supplied permissions and confirms disk deletion before watching the mutation", async () => {
    const remove = vi.spyOn(vmsApi, "delete").mockResolvedValue({
      resource: vm, targetGeneration: 1, mutationId: "delete-vm",
    });
    render(<VMActions vm={vm} allowedActions={{ delete: true }} />);
    expect(checkPermissions).toHaveBeenCalledWith([]);
    expect(screen.queryByRole("button", { name: "Stop build" })).toBeNull();
    const menu = await openMenu();
    expect(menu.getAllByRole("menuitem")).toHaveLength(1);
    fireEvent.click(menu.getByText("Delete"));
    const dialog = await screen.findByRole("dialog", { name: "Delete build?" });
    expect(dialog).toHaveTextContent("This permanently deletes the VM and its disk, and can't be undone.");
    expect(remove).not.toHaveBeenCalled();
    fireEvent.click(within(dialog).getByRole("button", { name: "Delete" }));
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    expect(remove).toHaveBeenCalledWith(vm.id, expect.any(String));
    expect(useMutationsStore.getState().watched["delete-vm"]).toMatchObject({
      resourceKind: "virtual_machine", kind: "delete", resourceId: vm.id,
    });
  });
});

describe("SandboxActions", () => {
  it("can start or stop from Error and stays busy until the stop converges", async () => {
    const stop = vi.spyOn(sandboxesApi, "stop").mockResolvedValue({
      resource: sandbox, targetGeneration: 2, mutationId: "stop-job",
    });
    const complete = vi.fn();
    render(<SandboxActions sandbox={sandbox} onActionComplete={complete} />);
    expect(checkPermissions).toHaveBeenCalledWith(
      ["start", "stop", "restart", "delete"].map((key) => ({
        key, action: `sandbox:${key}`, node: { type: "sandbox", id: sandbox.id },
      }))
    );
    const startButton = screen.getByRole("button", { name: "Start job" });
    const stopButton = screen.getByRole("button", { name: "Stop job" });
    expect(startButton).toBeEnabled();
    fireEvent.click(stopButton);
    await waitFor(() => expect(complete).toHaveBeenCalledTimes(1));
    expect(stop).toHaveBeenCalledWith(sandbox.id, expect.any(String));
    expect(toast.success).toHaveBeenCalledWith("Stopping job");
    expect(useMutationsStore.getState().watched["stop-job"]).toMatchObject({
      resourceKind: "sandbox", resourceName: "job", kind: "shutdown", resourceId: sandbox.id,
    });
    expect(startButton).toBeDisabled();
    expect(stopButton).toBeDisabled();
    expect(stopButton.querySelector(".animate-spin")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /More actions/ })).toBeDisabled();
  });

  it.each(["Stopped", "Suspended", "Exited"] as const)("can start from %s", (status) => {
    render(<SandboxActions sandbox={{ ...sandbox, status }} />);
    expect(screen.getByRole("button", { name: "Start job" })).toBeEnabled();
    expect(screen.queryByRole("button", { name: "Stop job" })).toBeNull();
  });

  it("omits VM actions and lets the user cancel sandbox deletion", async () => {
    const remove = vi.spyOn(sandboxesApi, "delete");
    render(<SandboxActions sandbox={{ ...sandbox, status: "Running" }} />);
    const menu = await openMenu();
    expect(menu.getAllByRole("menuitem").map((item) => item.textContent)).toEqual([
      "Stop", "Restart", "Delete",
    ]);
    fireEvent.click(menu.getByText("Delete"));
    const dialog = await screen.findByRole("dialog", { name: "Delete job?" });
    expect(dialog).toHaveTextContent("This permanently deletes the sandbox and can't be undone.");
    fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }));
    expect(screen.queryByRole("dialog")).toBeNull();
    expect(remove).not.toHaveBeenCalled();
  });
});
