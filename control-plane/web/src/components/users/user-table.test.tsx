import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { ConfirmationProvider } from "@/providers/confirmation-provider";
import type { User } from "@/types/api";
import { UserTable } from "./user-table";

const deleteUser = vi.hoisted(() => ({
  isPending: false,
  variables: undefined,
  mutateAsync: vi.fn(),
}));
vi.mock("@/lib/hooks/use-users", () => ({
  useDeleteUser: () => deleteUser,
  userErrorMessage: (_: unknown, fallback: string) => fallback,
}));
vi.mock("./edit-user-dialog", () => ({ EditUserDialog: () => null }));

const user = {
  id: "user-1",
  username: "sam",
  displayName: "Sam",
  email: "sam@example.com",
  isSystemAdmin: true,
  source: "local",
} as User;

function renderTable() {
  render(
    <ConfirmationProvider>
      <UserTable users={[user]} currentUserId="user-1" />
    </ConfirmationProvider>
  );
  fireEvent.click(screen.getByRole("button", { name: "Delete sam" }));
}

describe("UserTable", () => {
  afterEach(() => {
    cleanup();
    vi.clearAllMocks();
  });

  it("deletes a user only after confirmation, and warns about your own account", async () => {
    renderTable();
    expect(await screen.findByText(/This is your own account/)).toBeInTheDocument();
    expect(deleteUser.mutateAsync).not.toHaveBeenCalled();

    fireEvent.click(screen.getByRole("button", { name: "Delete" }));
    await waitFor(() => expect(deleteUser.mutateAsync).toHaveBeenCalledWith("user-1"));
  });

  it("keeps the user when the confirmation is canceled", async () => {
    renderTable();
    fireEvent.click(await screen.findByRole("button", { name: "Cancel" }));
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    expect(deleteUser.mutateAsync).not.toHaveBeenCalled();
  });
});
