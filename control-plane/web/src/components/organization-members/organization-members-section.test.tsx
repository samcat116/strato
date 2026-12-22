import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { iamApi } from "@/lib/api/iam";
import { organizationsApi } from "@/lib/api/organizations";
import { confirmAction } from "@/providers/confirmation-provider";
import { OrganizationMembersSection } from "./organization-members-section";

vi.mock("@/providers", () => ({ useAuth: () => ({ user: { id: "me" } }) }));
vi.mock("@/providers/confirmation-provider", () => ({ confirmAction: vi.fn() }));

const confirm = vi.mocked(confirmAction);

function renderSection(canManage = true) {
  render(
    <QueryClientProvider
      client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}
    >
      <OrganizationMembersSection orgId="org" canManage={canManage} />
    </QueryClientProvider>
  );
}

describe("OrganizationMembersSection", () => {
  beforeEach(() => {
    confirm.mockReset().mockResolvedValue(true);
    vi.spyOn(organizationsApi, "listMembers").mockResolvedValue([
      { id: "me", username: "me", displayName: "Me", email: "me@example.com", role: "admin", roleDisplayName: "admin" },
      { id: "ana", username: "ana", displayName: "Ana", email: "ana@example.com", role: "retired", roleDisplayName: "auditor" },
    ]);
    vi.spyOn(iamApi, "listBindableRoles").mockResolvedValue({
      roles: [
        { id: "admin", name: "admin" },
        { id: "viewer", name: "viewer" },
      ],
    } as Awaited<ReturnType<typeof iamApi.listBindableRoles>>);
  });
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("changes a role, and can take it away without removing the member", async () => {
    const update = vi.spyOn(organizationsApi, "updateMemberRole").mockResolvedValue({ ceilings: [] });
    renderSection();
    const select = await screen.findByRole("combobox", { name: "Role of Ana" });
    await within(select).findByRole("option", { name: "viewer" });
    expect(select).toHaveDisplayValue("auditor");

    fireEvent.change(select, { target: { value: "" } });

    await waitFor(() => expect(update).toHaveBeenCalledWith("org", "ana", null));
    expect(confirm).not.toHaveBeenCalled();
  });

  it("asks before changing the viewer's own role", async () => {
    confirm.mockResolvedValue(false);
    const update = vi.spyOn(organizationsApi, "updateMemberRole");
    renderSection();
    const select = await screen.findByRole("combobox", { name: "Role of Me" });
    await within(select).findByRole("option", { name: "viewer" });

    fireEvent.change(select, { target: { value: "viewer" } });

    await waitFor(() => expect(confirm).toHaveBeenCalled());
    expect(update).not.toHaveBeenCalled();
  });

  it("is read-only for a viewer who can't manage the organization", async () => {
    renderSection(false);

    expect(await screen.findByText("ana@example.com")).toBeInTheDocument();
    expect(screen.queryByRole("combobox")).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Add Member" })).not.toBeInTheDocument();
    expect(iamApi.listBindableRoles).not.toHaveBeenCalled();
  });
});
