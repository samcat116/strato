import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { ApiError } from "@/lib/api/client";
import { volumesApi } from "@/lib/api/volumes";
import type { Volume } from "@/types/api";
import { AttachVolumeDialog } from "./attach-volume-dialog";

vi.mock("@/lib/hooks/use-vms", () => ({
  useVMs: () => ({
    data: [
      { id: "vm-1", name: "web", status: "Running", projectId: "project-1", environment: "production" },
      { id: "vm-2", name: "test", status: "Running", projectId: "project-1", environment: "development" },
      { id: "vm-3", name: "other", status: "Running", projectId: "project-2", environment: "production" },
    ],
    isLoading: false,
  }),
}));

const volume = {
  id: "volume-1",
  name: "data",
  projectId: "project-1",
  environment: "production",
} as Volume;

function renderDialog() {
  const onOpenChange = vi.fn();
  render(<AttachVolumeDialog volume={volume} open onOpenChange={onOpenChange} />);
  fireEvent.change(screen.getByLabelText("Virtual Machine"), {
    target: { value: "vm-1" },
  });
  return onOpenChange;
}

const bootOrder = () => screen.getByLabelText<HTMLInputElement>("Boot order (optional)");
const attach = () => fireEvent.click(screen.getByRole("button", { name: "Attach" }));

describe("AttachVolumeDialog", () => {
  beforeEach(() => {
    vi.spyOn(volumesApi, "attach").mockResolvedValue({} as never);
  });
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("offers only the VMs in the volume's project and environment", () => {
    renderDialog();
    expect(screen.getAllByRole("option").map((option) => option.textContent)).toEqual([
      "Select a VM",
      "web (Running)",
    ]);
  });

  it("leaves out the options that weren't chosen", async () => {
    renderDialog();
    attach();

    await waitFor(() => expect(volumesApi.attach).toHaveBeenCalled());
    const [, payload] = vi.mocked(volumesApi.attach).mock.calls[0];
    expect(JSON.parse(JSON.stringify(payload))).toEqual({ vmId: "vm-1" });
  });

  it("sends the boot order and read-only", async () => {
    renderDialog();
    fireEvent.change(bootOrder(), { target: { value: "0" } });
    fireEvent.click(screen.getByLabelText("Read-only"));
    attach();

    await waitFor(() =>
      expect(volumesApi.attach).toHaveBeenCalledWith(
        "volume-1",
        expect.objectContaining({ bootOrder: 0, readonly: true }),
        expect.any(String)
      )
    );
  });

  it("explains a boot order conflict next to the field and keeps the entries", async () => {
    vi.mocked(volumesApi.attach).mockRejectedValue(
      new ApiError(409, "Boot order 1 is already in use on this VM")
    );
    const onOpenChange = renderDialog();
    fireEvent.change(screen.getByLabelText("Device Name (optional)"), {
      target: { value: "scratch" },
    });
    fireEvent.change(bootOrder(), { target: { value: "1" } });
    attach();

    expect(await screen.findByRole("alert")).toHaveTextContent(
      "Boot order 1 is already in use on this VM"
    );
    expect(bootOrder()).toBeInvalid();
    expect(bootOrder().value).toBe("1");
    expect(screen.getByLabelText<HTMLInputElement>("Device Name (optional)").value).toBe("scratch");
    expect(onOpenChange).not.toHaveBeenCalled();

    fireEvent.change(bootOrder(), { target: { value: "2" } });
    expect(screen.queryByRole("alert")).toBeNull();
  });
});
