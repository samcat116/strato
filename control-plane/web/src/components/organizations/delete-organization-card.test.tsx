import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { toast } from "sonner";
import { DeleteOrganizationCard } from "./delete-organization-card";

const mocks = vi.hoisted(() => ({
  remove: vi.fn(),
  refresh: vi.fn(),
  switchOrg: vi.fn(),
  replace: vi.fn(),
  currentOrg: { id: "o-1" },
}));

vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));
vi.mock("next/navigation", () => ({
  useRouter: () => ({ replace: mocks.replace }),
}));
vi.mock("@/lib/api/organizations", () => ({
  organizationsApi: { delete: mocks.remove },
}));
vi.mock("@/providers", () => ({
  useOrganization: () => ({
    currentOrg: mocks.currentOrg,
    refresh: mocks.refresh,
    switchOrg: mocks.switchOrg,
  }),
}));

function confirmDelete() {
  render(<DeleteOrganizationCard organization={{ id: "o-1", name: "Acme" }} />);
  fireEvent.click(screen.getByRole("button", { name: "Delete Organization" }));
  const submit = screen.getByRole<HTMLButtonElement>("button", {
    name: "Delete Organization",
  });
  const name = screen.getByLabelText("Type Acme to confirm");
  fireEvent.change(name, { target: { value: "acme" } });
  expect(submit.disabled).toBe(true);
  fireEvent.change(name, { target: { value: "Acme" } });
  fireEvent.click(submit);
}

beforeEach(() => {
  mocks.currentOrg = { id: "o-1" };
  mocks.remove.mockResolvedValue(undefined);
  mocks.switchOrg.mockResolvedValue(undefined);
  mocks.refresh.mockResolvedValue([{ id: "o-2" }]);
});

afterEach(() => {
  cleanup();
  vi.resetAllMocks();
});

describe("DeleteOrganizationCard", () => {
  it("deletes once the name is typed, then switches to another organization", async () => {
    confirmDelete();
    await waitFor(() => expect(toast.success).toHaveBeenCalled());
    expect(mocks.remove).toHaveBeenCalledWith("o-1");
    expect(mocks.switchOrg).toHaveBeenCalledWith("o-2");
    expect(mocks.replace).toHaveBeenCalledWith("/settings/organization");
  });

  it("stays in the current organization when deleting another one", async () => {
    mocks.currentOrg = { id: "o-2" };
    confirmDelete();
    await waitFor(() => expect(toast.success).toHaveBeenCalled());
    expect(mocks.switchOrg).not.toHaveBeenCalled();
  });

  it("explains a refused delete and keeps the dialog open", async () => {
    const reason =
      "Cannot delete organization: web still contain VMs or sandboxes. Delete or move those workloads first.";
    mocks.remove.mockRejectedValue(new Error(reason));
    confirmDelete();
    await waitFor(() => expect(toast.error).toHaveBeenCalledWith(reason));
    expect(mocks.refresh).not.toHaveBeenCalled();
    expect(screen.getByRole("dialog")).toBeTruthy();
  });

  it("does not offer to delete the default organization", () => {
    render(
      <DeleteOrganizationCard
        organization={{ id: "o-1", name: "Default Organization" }}
      />
    );
    expect(
      screen.getByRole<HTMLButtonElement>("button", {
        name: "Delete Organization",
      }).disabled
    ).toBe(true);
    expect(screen.getByText(/can't be deleted/)).toBeTruthy();
  });
});
