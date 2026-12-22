import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { toast } from "sonner";
import { afterEach, describe, expect, it, vi } from "vitest";

import { FormDialog } from "./form-dialog";

vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

function renderDialog(onSubmit: () => Promise<unknown>) {
  const onOpenChange = vi.fn();
  render(
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Edit thing"
      submitLabel="Save Changes"
      onSubmit={onSubmit}
      successMessage="Thing updated"
      errorFallback="Failed to save thing"
    >
      <input aria-label="Name" defaultValue="web" />
    </FormDialog>
  );
  return onOpenChange;
}

describe("FormDialog", () => {
  it("closes and reports success once the request succeeds", async () => {
    const onOpenChange = renderDialog(() => Promise.resolve());

    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));

    await waitFor(() => expect(onOpenChange).toHaveBeenCalledWith(false));
    expect(toast.success).toHaveBeenCalledWith("Thing updated");
  });

  it("stays open and says why when the request fails", async () => {
    const onOpenChange = renderDialog(() =>
      Promise.reject(new Error("Name is taken"))
    );

    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));

    await waitFor(() =>
      expect(toast.error).toHaveBeenCalledWith("Name is taken")
    );
    expect(onOpenChange).not.toHaveBeenCalled();
    expect(
      (screen.getByLabelText("Name") as HTMLInputElement).value
    ).toBe("web");
  });

  it("does not submit twice while a request is in flight", () => {
    const onSubmit = vi.fn(() => new Promise(() => {}));
    renderDialog(onSubmit);
    const form = screen.getByLabelText("Name").closest("form")!;

    fireEvent.submit(form);
    fireEvent.submit(form);

    expect(onSubmit).toHaveBeenCalledTimes(1);
  });
});
