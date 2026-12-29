import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { api, apiClient } from "@/lib/api/client";
import { ManageGroupMembersDialog } from "./manage-group-members-dialog";
import type { Group } from "@/types/api";

vi.mock("@/lib/api/client", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@/lib/api/client")>()),
  api: { get: vi.fn(), post: vi.fn() },
  apiClient: vi.fn(),
}));
vi.mock("@/providers/confirmation-provider", () => ({
  confirmAction: () => Promise.resolve(true),
}));
vi.mock("./group-machines", () => ({ GroupMachines: () => null }));
vi.mock("@/lib/hooks", async () => ({
  ...(await import("@/lib/hooks/use-groups")),
  ...(await import("@/lib/hooks/use-organization-members")),
}));
afterEach(() => {
  cleanup();
  vi.resetAllMocks();
});

it("adds and removes selected users in a single request each", async () => {
  const people = ["Kai", "Mel", "Rio", "Lee"].map((id) => ({
    id,
    username: id,
    email: id + "@example.org",
  }));
  const url = "/api/organizations/org/groups/group/members";
  vi.mocked(api.get).mockImplementation(async (path) =>
    path === url ? people.slice(0, 2) : people
  );
  render(
    <QueryClientProvider client={new QueryClient()}>
      <ManageGroupMembersDialog
        open
        orgId="org"
        group={{ id: "group", name: "Ops" } as Group}
        canManage
        onOpenChange={vi.fn()}
      />
    </QueryClientProvider>
  );
  fireEvent.click(await screen.findByLabelText(/Rio/));
  fireEvent.click(screen.getByLabelText(/Lee/));
  fireEvent.click(screen.getByText("Add selected (2)"));
  await waitFor(() =>
    expect(api.post).toHaveBeenCalledExactlyOnceWith(url, { userIds: ["Rio", "Lee"] })
  );
  await waitFor(() => expect(screen.getByLabelText("Select Kai for removal")).toBeEnabled());
  fireEvent.click(screen.getByLabelText("Select Kai for removal"));
  fireEvent.click(screen.getByLabelText("Select Mel for removal"));
  fireEvent.click(screen.getByText("Remove selected (2)"));
  await waitFor(() =>
    expect(apiClient).toHaveBeenCalledExactlyOnceWith(url, {
      method: "DELETE",
      body: JSON.stringify({ userIds: ["Kai", "Mel"] }),
    })
  );
});

it("refreshes partial additions and only retries members still missing", async () => {
  const people = ["Kai", "Mel"].map((id) => ({ id, username: id, email: id + "@example.org" }));
  const url = "/api/organizations/org/groups/group/members";
  let added = 0;
  vi.mocked(api.get).mockImplementation(async (path) =>
    path === url ? people.slice(0, added) : people
  );
  vi.mocked(api.post).mockImplementationOnce(async () => {
    added = 1;
    throw new Error("Second member failed");
  });
  render(
    <QueryClientProvider client={new QueryClient()}>
      <ManageGroupMembersDialog
        open
        orgId="org"
        group={{ id: "group", name: "Ops" } as Group}
        canManage
        onOpenChange={vi.fn()}
      />
    </QueryClientProvider>
  );
  fireEvent.click(await screen.findByLabelText(/Kai/));
  fireEvent.click(screen.getByLabelText(/Mel/));
  fireEvent.click(screen.getByText("Add selected (2)"));
  expect(await screen.findByLabelText("Select Kai for removal")).toBeVisible();
  const retry = screen.getByText("Add selected (1)");
  await waitFor(() => expect(retry).toBeEnabled());
  fireEvent.click(retry);
  await waitFor(() => expect(api.post).toHaveBeenLastCalledWith(url, { userIds: ["Mel"] }));
});

const synced = (active: boolean) =>
  ({ id: "group", name: "Ops", managedBy: { type: "scim", active } }) as Group;

it.each([
  [true, ["Mel", "Rio"]],
  [false, ["Kai", "Mel", "Rio"]],
])("in a synced group, offers to remove only whom the sync didn't add (active: %s)", async (active, removable) => {
  const people = (["scim", "manual", undefined] as const).map((source, index) => {
    const id = ["Kai", "Mel", "Rio"][index];
    const managed = active && source === "scim";
    return { id, username: id, email: id + "@example.org", source, managed };
  });
  const lee = { id: "Lee", username: "Lee", email: "Lee@example.org" };
  vi.mocked(api.get).mockImplementation(async (path) =>
    path.includes("/groups/") ? people : [...people, lee]
  );
  render(
    <QueryClientProvider client={new QueryClient()}>
      <ManageGroupMembersDialog
        open
        orgId="org"
        group={synced(active)}
        canManage
        onOpenChange={vi.fn()}
      />
    </QueryClientProvider>
  );
  expect(await screen.findByText("Added by hand")).toBeVisible();
  expect(screen.getByText(/didn't name 2 people/)).toBeVisible();
  expect(
    screen.getAllByLabelText(/^Remove /).map((button) => button.getAttribute("aria-label"))
  ).toEqual(removable.map((name) => `Remove ${name}`));
  if (active) expect(screen.queryByText("Available people")).toBeNull();
  else expect(await screen.findByLabelText(/Lee/)).toBeVisible();
});
