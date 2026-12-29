import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ServiceAccountsSection } from "./service-accounts-section";

const { setRole, updateAccount, register, permissions, toastError } = vi.hoisted(() => ({
  setRole: vi.fn(),
  updateAccount: vi.fn(),
  register: vi.fn(),
  permissions: {} as Record<string, boolean>,
  toastError: vi.fn(),
}));

vi.mock("@/lib/hooks/use-permissions", () => ({ usePermissions: () => ({ permissions: {} }) }));
vi.mock("@/lib/hooks/use-label-keys", () => ({ useLabelKeys: () => [] }));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: toastError } }));
vi.mock("@/lib/hooks", () => ({ usePermissions: () => ({ permissions }) }));
vi.mock("@/lib/hooks/use-project-integrations", () => ({
  useServiceAccounts: () => ({
    data: [
      { id: "sa-1", name: "deploy-bot", description: "Deploys", projectId: "p-1", projectRoles: ["viewer"] },
    ],
  }),
  useUpdateServiceAccount: () => ({ mutateAsync: updateAccount }),
  useDeleteServiceAccount: () => ({ isPending: false }),
  useCreateServiceAccount: () => ({ mutateAsync: vi.fn() }),
  useSetServiceAccountRole: () => ({ mutateAsync: setRole, isPending: false }),
  useServiceAccountRegistrations: () => ({ data: [] }),
  useCreateServiceAccountRegistration: () => ({
    mutateAsync: register,
    isPending: false,
  }),
  useDeleteServiceAccountRegistration: () => ({ isPending: false }),
}));

function openAccess() {
  render(
    <ServiceAccountsSection projectId="p-1" canCreate canManageAccess />
  );
  fireEvent.click(
    screen.getByRole("button", { name: "Manage access for deploy-bot" })
  );
}

beforeEach(() => {
  permissions["delete:sa-1"] = true;
  permissions["update:sa-1"] = true;
});

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("ServiceAccountsSection", () => {
  it("offers only what the user may do", () => {
    permissions["delete:sa-1"] = false;
    permissions["update:sa-1"] = false;
    render(
      <ServiceAccountsSection
        projectId="p-1"
        canCreate={false}
        canManageAccess={false}
      />
    );
    expect(screen.getByText("deploy-bot")).toBeTruthy();
    // Whoever sees the account may read its labels.
    expect(screen.getAllByRole("button")).toEqual([
      screen.getByRole("button", { name: "Filter by Label" }),
      screen.getByRole("button", { name: "Labels and annotations of deploy-bot" }),
    ]);
  });

  it("edits the description and can clear it", async () => {
    updateAccount.mockResolvedValue(undefined);
    render(<ServiceAccountsSection projectId="p-1" canCreate canManageAccess />);
    fireEvent.click(screen.getByRole("button", { name: "Edit deploy-bot" }));
    expect(screen.getByLabelText<HTMLInputElement>("Name").readOnly).toBe(true);
    fireEvent.change(screen.getByLabelText("Description (optional)"), {
      target: { value: "" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));
    await waitFor(() =>
      expect(updateAccount).toHaveBeenCalledWith({ id: "sa-1", description: "" })
    );
  });

  it("starts from the current role and can clear it", async () => {
    setRole.mockResolvedValue(undefined);
    openAccess();
    const role = screen.getByLabelText<HTMLSelectElement>("Project role");
    expect(role.value).toBe("viewer");
    fireEvent.change(role, { target: { value: "" } });
    fireEvent.click(screen.getByRole("button", { name: "Save Role" }));
    await waitFor(() => expect(setRole).toHaveBeenCalledWith(null));
  });

  it("keeps a SPIFFE ID that was refused", async () => {
    register.mockRejectedValue(new Error("Already registered"));
    openAccess();
    const input = screen.getByLabelText<HTMLInputElement>("SPIFFE ID");
    fireEvent.change(input, { target: { value: "spiffe://acme.test/api" } });
    fireEvent.click(screen.getByRole("button", { name: "Register" }));
    await waitFor(() =>
      expect(toastError).toHaveBeenCalledWith("Already registered")
    );
    expect(register).toHaveBeenCalledWith("spiffe://acme.test/api");
    expect(input.value).toBe("spiffe://acme.test/api");
  });
});
