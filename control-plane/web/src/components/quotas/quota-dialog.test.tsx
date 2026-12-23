import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { HierarchyQuota } from "@/types/api";
import { QuotaDialog } from "./quota-dialog";

const { create, update, toastError } = vi.hoisted(() => ({
  create: vi.fn(),
  update: vi.fn(),
  toastError: vi.fn(),
}));

vi.mock("@/lib/hooks", () => ({
  useCreateQuota: () => ({ mutateAsync: create }),
  useUpdateQuota: () => ({ mutateAsync: update }),
  quotaErrorMessage: (error: Error) => error.message,
}));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: toastError } }));

const quota = {
  id: "q-1",
  name: "default",
  environment: null,
  isEnabled: true,
  limits: {
    maxVCPUs: 8,
    maxMemoryGB: 16,
    maxStorageGB: 100,
    maxVMs: 10,
    maxVolumes: 4,
    maxNetworks: 5,
  },
} as unknown as HierarchyQuota;

function edit() {
  const onOpenChange = vi.fn();
  render(
    <QuotaDialog open onOpenChange={onOpenChange} quota={quota} scopeLabel="platform" />
  );
  return onOpenChange;
}

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("QuotaDialog", () => {
  it("sends only the limits that were changed", async () => {
    update.mockResolvedValue(undefined);
    const onOpenChange = edit();
    fireEvent.change(screen.getByLabelText("Max VMs"), { target: { value: "12" } });
    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));

    await waitFor(() => expect(onOpenChange).toHaveBeenCalledWith(false));
    expect(update).toHaveBeenCalledWith({ quotaId: "q-1", data: { maxVMs: 12 } });
  });

  it("asks for the volume limit to be removed when it is blanked", async () => {
    update.mockResolvedValue(undefined);
    edit();
    fireEvent.change(screen.getByLabelText("Max Volumes (optional)"), { target: { value: "" } });
    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));

    await waitFor(() =>
      expect(update).toHaveBeenCalledWith({ quotaId: "q-1", data: { maxVolumes: 0 } })
    );
  });

  it("stays open with the entered values when the save fails", async () => {
    update.mockRejectedValue(new Error("New VM limit cannot be below current reservation"));
    const onOpenChange = edit();
    fireEvent.change(screen.getByLabelText("Max VMs"), { target: { value: "1" } });
    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));

    await waitFor(() =>
      expect(toastError).toHaveBeenCalledWith("New VM limit cannot be below current reservation")
    );
    expect(onOpenChange).not.toHaveBeenCalled();
    expect(screen.getByLabelText("Max VMs")).toHaveValue(1);
  });

  it("refuses a limit that isn't positive without calling the API", async () => {
    render(
      <QuotaDialog
        open
        onOpenChange={vi.fn()}
        target={{ scope: "organization", organizationId: "org-1" } as never}
        scopeLabel="acme"
      />
    );
    fireEvent.change(screen.getByLabelText("Quota Name"), { target: { value: "default" } });
    fireEvent.change(screen.getByLabelText("Max vCPUs"), { target: { value: "0" } });
    fireEvent.click(screen.getByRole("button", { name: "Create Quota" }));

    await waitFor(() =>
      expect(toastError).toHaveBeenCalledWith("All limits must be positive numbers")
    );
    expect(create).not.toHaveBeenCalled();
  });
});
