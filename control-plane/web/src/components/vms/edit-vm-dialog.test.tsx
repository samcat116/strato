import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { vmsApi } from "@/lib/api/vms";
import type { VM } from "@/types/api";
import { EditVMDialog } from "./edit-vm-dialog";

const GIB = 1024 ** 3;
const vm = {
  id: "vm-1",
  name: "web",
  hostname: "web",
  description: "",
  projectId: "project-1",
  status: "Running",
  cpu: 2,
  maxCpu: 4,
  memory: 2 * GIB,
  maxMemory: 8 * GIB,
  metadataEnabled: true,
  hypervisorType: "qemu",
} as VM;

function renderDialog(overrides: Partial<VM> = {}) {
  const onClose = vi.fn();
  render(
    <QueryClientProvider client={new QueryClient()}>
      <EditVMDialog vm={{ ...vm, ...overrides }} onClose={onClose} onSaved={vi.fn()} />
    </QueryClientProvider>
  );
  return onClose;
}

const save = () => screen.getByRole<HTMLButtonElement>("button", { name: "Save Changes" });

describe("EditVMDialog", () => {
  beforeEach(() => {
    vi.spyOn(vmsApi, "update").mockResolvedValue(vm);
    vi.spyOn(vmsApi, "cpuTypes").mockResolvedValue({
      default: "x86-64-v3",
      types: ["host", "x86-64-v2", "x86-64-v3", "EPYC-Milan"],
    });
  });
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("sends only the fields that changed", async () => {
    const onClose = renderDialog();
    expect(save().disabled).toBe(true);

    fireEvent.change(screen.getByLabelText("Memory (GiB)"), {
      target: { value: "4" },
    });
    fireEvent.click(save());

    await waitFor(() => expect(onClose).toHaveBeenCalled());
    expect(vmsApi.update).toHaveBeenCalledWith(
      "vm-1",
      { memory: 4 * GIB },
      expect.any(String)
    );
  });

  it("limits a running VM to growing within its ceiling", () => {
    renderDialog();

    const cpu = screen.getByLabelText<HTMLInputElement>("CPU cores");
    expect(cpu.min).toBe("2");
    expect(cpu.max).toBe("4");
  });

  it("lets a stopped VM shrink or outgrow its ceiling", () => {
    renderDialog({ status: "Shutdown" });

    const cpu = screen.getByLabelText<HTMLInputElement>("CPU cores");
    expect(cpu.min).toBe("1");
    expect(cpu.max).toBe("");
  });

  it("does not offer a resize while the VM is paused", () => {
    renderDialog({ status: "Paused" });

    expect(screen.getByLabelText<HTMLInputElement>("CPU cores").disabled).toBe(true);
    expect(screen.getByLabelText<HTMLInputElement>("Name").disabled).toBe(false);
  });

  it("offers to resize an Apple Virtualization VM only when it is shut down", () => {
    const apple = { hypervisorType: "apple_virtualization" } as const;
    renderDialog(apple);

    expect(screen.getByLabelText("Memory (GiB)")).toBeDisabled();
    expect(
      screen.getByText("Shut the VM down to change its CPU or memory.")
    ).toBeInTheDocument();

    cleanup();
    renderDialog({ ...apple, status: "Shutdown" });
    expect(screen.getByLabelText("Memory (GiB)")).toBeEnabled();
  });

  it("doesn't undo a resize made while the dialog is open", async () => {
    const queryClient = new QueryClient();
    const dialog = (current: VM) => (
      <QueryClientProvider client={queryClient}>
        <EditVMDialog vm={current} onClose={vi.fn()} onSaved={vi.fn()} />
      </QueryClientProvider>
    );
    const view = render(dialog(vm));
    view.rerender(dialog({ ...vm, cpu: 4 }));

    fireEvent.change(screen.getByLabelText("Name"), { target: { value: "api" } });
    fireEvent.click(save());

    await waitFor(() =>
      expect(vmsApi.update).toHaveBeenCalledWith(
        "vm-1",
        { name: "api" },
        expect.any(String)
      )
    );
  });

  it("accepts the size of a VM with very little memory", () => {
    renderDialog({ status: "Shutdown", memory: 64 * 1024 ** 2 });

    expect(
      screen.getByLabelText<HTMLInputElement>("Memory (GiB)").checkValidity()
    ).toBe(true);
  });

  it("sets a limit on the running VM's memory", async () => {
    renderDialog();

    fireEvent.change(screen.getByLabelText("Memory limit (GiB, optional)"), {
      target: { value: "1.5" },
    });
    fireEvent.click(save());

    await waitFor(() =>
      expect(vmsApi.update).toHaveBeenCalledWith(
        "vm-1",
        { balloonTarget: 1.5 * GIB },
        expect.any(String)
      )
    );
  });

  it("clears the memory limit with an explicit null", async () => {
    renderDialog({ balloonTarget: GIB });

    const limit = screen.getByLabelText<HTMLInputElement>("Memory limit (GiB, optional)");
    expect(limit.value).toBe("1");
    fireEvent.change(limit, { target: { value: "" } });
    fireEvent.click(save());

    await waitFor(() =>
      expect(vmsApi.update).toHaveBeenCalledWith(
        "vm-1",
        { balloonTarget: null },
        expect.any(String)
      )
    );
  });

  it("keeps the memory limit within the VM's memory", () => {
    renderDialog();

    const limit = screen.getByLabelText<HTMLInputElement>("Memory limit (GiB, optional)");
    fireEvent.change(limit, { target: { value: "3" } });
    expect(limit.checkValidity()).toBe(false);
    fireEvent.change(screen.getByLabelText("Memory (GiB)"), { target: { value: "4" } });
    expect(limit.checkValidity()).toBe(true);
  });

  it.each(["firecracker", "apple_virtualization"] as const)(
    "offers no memory limit on %s",
    (hypervisorType) => {
      renderDialog({ hypervisorType });
      expect(screen.queryByLabelText("Memory limit (GiB, optional)")).toBeNull();
    }
  );

  it("changes the CPU type of a stopped VM", async () => {
    renderDialog({ status: "Shutdown", cpuType: "host" });

    await screen.findByRole("option", { name: "x86-64-v3" });
    fireEvent.change(screen.getByLabelText("CPU type"), {
      target: { value: "x86-64-v3" },
    });
    fireEvent.click(save());

    await waitFor(() =>
      expect(vmsApi.update).toHaveBeenCalledWith(
        "vm-1",
        { cpuType: "x86-64-v3" },
        expect.any(String)
      )
    );
  });

  it("keeps showing a CPU type that no host offers any more", () => {
    renderDialog({ status: "Shutdown", cpuType: "Opteron_G3" });

    expect(screen.getByLabelText<HTMLSelectElement>("CPU type").value).toBe("Opteron_G3");
    expect(save().disabled).toBe(true);
  });

  it("does not change the CPU type of a running VM", () => {
    renderDialog({ cpuType: "x86-64-v3" });

    expect(screen.getByLabelText<HTMLSelectElement>("CPU type").disabled).toBe(true);
  });

  it("offers no CPU type on Firecracker", () => {
    renderDialog({ hypervisorType: "firecracker" });

    expect(screen.queryByLabelText("CPU type")).toBeNull();
  });
});
