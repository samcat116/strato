import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { ConfirmationProvider } from "@/providers/confirmation-provider";
import type { AccessPolicy, User } from "@/types/api";
import { UserTable } from "./user-table";

const deleteUser = vi.hoisted(() => ({
  isPending: false,
  variables: undefined,
  mutateAsync: vi.fn(),
}));
const router = vi.hoisted(() => ({ push: vi.fn() }));
vi.mock("next/navigation", () => ({ useRouter: () => router }));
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
      <UserTable users={[user]} adminPolicies={[]} currentUserId="user-1" />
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

  it("offers to make someone system admin who isn't yet", () => {
    const other = { ...user, id: "user-2", username: "ana", isSystemAdmin: false };
    render(<UserTable users={[user, other]} adminPolicies={[]} />);
    expect(screen.queryByRole("button", { name: "Make sam system admin" })).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Make ana system admin" }));
    expect(router.push).toHaveBeenCalledWith(
      "/access/policies/new?where=platform/00000000-0000-0000-0000-0000000000ff&who=user/user-2"
    );
  });

  it("links a system admin to the policies behind it, and says when they end", () => {
    const helper = { ...user, id: "user-2", username: "ana" };
    const former = { ...user, id: "user-3", username: "lee", isSystemAdmin: false };
    const policy = (id: string, person: User, end = {}) =>
      ({ id, name: id, who: [{ type: "user", id: person.id }], ended: false, ...end }) as AccessPolicy;
    render(
      <UserTable
        users={[user, helper, former]}
        adminPolicies={[
          policy("lasting", user),
          policy("upgrade", helper, { until: "2027-02-02T00:00:00Z" }),
          policy("past", former, { until: "2026-02-02T00:00:00Z", ended: true }),
        ]}
      />
    );

    const links = screen.getAllByRole("link");
    expect(links.map((link) => link.getAttribute("href"))).toEqual([
      "/access/policies/lasting",
      "/access/policies/upgrade",
      "/access/policies/past",
    ]);
    expect(links[0]).toHaveTextContent(/^System Admin$/);
    expect(links[1]).toHaveTextContent(/^System Admin until /);
    expect(links[2]).toHaveTextContent(/^System Admin ended /);
    expect(screen.getAllByText("User")).toHaveLength(1);
  });

  it("shows the time when a policy ends during a day", () => {
    const until = new Date(2027, 1, 2, 14, 30).toISOString();
    const policy = { id: "p", name: "p", who: [{ type: "user", id: user.id }], ended: false, until };
    render(<UserTable users={[user]} adminPolicies={[policy as AccessPolicy]} />);

    expect(screen.getByRole("link")).toHaveTextContent(/2:30/);
  });

  it("still marks a system admin whose policy hasn't loaded", () => {
    render(<UserTable users={[user]} adminPolicies={[]} />);

    expect(screen.getByText("System Admin")).toBeInTheDocument();
    expect(screen.queryByRole("link")).toBeNull();
  });

  it("keeps the user when the confirmation is canceled", async () => {
    renderTable();
    fireEvent.click(await screen.findByRole("button", { name: "Cancel" }));
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    expect(deleteUser.mutateAsync).not.toHaveBeenCalled();
  });
});
