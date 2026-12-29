import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { ApiError } from "@/lib/api/client";
import { organizationsApi } from "@/lib/api/organizations";
import { confirmAction } from "@/providers/confirmation-provider";
import { OrganizationInvitations } from "./organization-invitations";
import { OrganizationMembersSection } from "./organization-members-section";

const organization = vi.hoisted(() => ({ refresh: vi.fn(), switchOrg: vi.fn() }));
const router = vi.hoisted(() => ({ push: vi.fn() }));
vi.mock("next/navigation", () => ({ useRouter: () => router }));
vi.mock("@/providers", () => ({
  useAuth: () => ({ user: { id: "me" } }),
  useOrganization: () => organization,
}));
vi.mock("@/components/layout/org-access-page", () => ({
  PageActions: ({ children }: { children: React.ReactNode }) => children,
}));
vi.mock("@/providers/confirmation-provider", () => ({ confirmAction: vi.fn() }));

const permissions = vi.hoisted(() => ({ set_policy: true }));
vi.mock("@/lib/hooks/use-permissions", () => ({ usePermissions: () => ({ permissions }) }));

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

const invite = {
  id: "invite",
  organizationID: "org",
  organizationName: "Example Team",
  username: "alice",
  userEmail: "alice@example.com",
  roleDisplayName: "viewer",
  expiresAt: "2030-05-20T00:00:00Z",
};

describe("OrganizationMembersSection", () => {
  beforeEach(() => {
    confirm.mockReset().mockResolvedValue(true);
    permissions.set_policy = true;
    vi.spyOn(organizationsApi, "listInvitations").mockResolvedValue([]);
    vi.spyOn(organizationsApi, "listMembers").mockResolvedValue([
      { id: "me", username: "me", displayName: "Me", email: "me@example.com", role: "admin", roleDisplayName: "admin" },
      { id: "ana", username: "ana", displayName: "Ana", email: "ana@example.com", role: "retired", roleDisplayName: "auditor" },
    ]);
  });
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("shows the labels people carry and the groups they come from, to who may read groups", async () => {
    vi.mocked(organizationsApi.listMembers).mockResolvedValue([
      {
        id: "ana",
        username: "ana",
        displayName: "Ana",
        email: "ana@example.com",
        labels: [
          { key: "team", value: "payments", groups: [{ id: "g1", name: "Payments" }, { id: "g2", name: "On call" }] },
        ],
      },
      { id: "me", username: "me", displayName: "Me", email: "me@example.com", labels: [] },
    ]);
    renderSection();
    const row = (await screen.findByText("Ana")).closest("tr")!;
    expect(within(row).getByText("team=payments")).toBeTruthy();
    expect(within(row).getByText("from Payments, On call")).toBeTruthy();
    cleanup();

    vi.mocked(organizationsApi.listMembers).mockResolvedValue([
      { id: "ana", username: "ana", displayName: "Ana", email: "ana@example.com" },
    ]);
    renderSection();
    await screen.findByText("Ana");
    expect(screen.queryByRole("columnheader", { name: "Labels" })).toBeNull();
  });

  it("invites a user without adding them to the member list and lets the admin withdraw", async () => {
    const send = vi.spyOn(organizationsApi, "addMember").mockResolvedValue({ ceilings: [] });
    const cancel = vi.spyOn(organizationsApi, "cancelInvitation").mockResolvedValue(undefined);
    vi.spyOn(organizationsApi, "invitableAccount").mockResolvedValue({
      accountID: "alice-id",
      username: "alice",
      displayName: "Alice Adams",
    });
    vi.mocked(organizationsApi.listInvitations).mockResolvedValueOnce([]).mockResolvedValueOnce([invite]);
    renderSection();
    fireEvent.click(await screen.findByRole("button", { name: "Invite Member" }));
    const dialog = within(screen.getByRole("dialog"));
    fireEvent.change(dialog.getByLabelText("Email"), { target: { value: invite.userEmail } });
    fireEvent.change(dialog.getByLabelText("Access"), { target: { value: "viewer" } });
    const submit = dialog.getByRole("button", { name: "Invite Member" });
    expect(submit).toBeDisabled();
    expect(await dialog.findByText("(Alice Adams)", { exact: false })).toHaveTextContent(
      "Invites alice (Alice Adams)"
    );
    fireEvent.click(submit);
    expect(await screen.findByText("alice (alice@example.com)")).toBeInTheDocument();
    expect(send).toHaveBeenCalledWith(
      "org",
      { userEmail: invite.userEmail, username: "alice", accountID: "alice-id", access: "viewer" }
    );
    expect(organizationsApi.listMembers).toHaveBeenCalledTimes(1);
    fireEvent.click(screen.getByRole("button", { name: "Withdraw" }));
    await waitFor(() => expect(cancel).toHaveBeenCalledWith(invite));
    await waitFor(() => expect(screen.queryByText("alice (alice@example.com)")).not.toBeInTheDocument());
  });

  it("doesn't invite when no account has the address", async () => {
    vi.spyOn(organizationsApi, "invitableAccount").mockRejectedValue(new ApiError(404, "Not found"));
    renderSection();
    fireEvent.click(await screen.findByRole("button", { name: "Invite Member" }));
    const dialog = within(screen.getByRole("dialog"));
    fireEvent.change(dialog.getByLabelText("Email"), { target: { value: "bob@example.com" } });

    expect(await dialog.findByText("No account uses this address.")).toBeInTheDocument();
    expect(dialog.getByRole("button", { name: "Invite Member" })).toBeDisabled();
  });

  it.each(["Accept", "Decline"])("waits for the invitee to choose %s", async (action) => {
    const accept = vi.spyOn(organizationsApi, "acceptInvitation").mockResolvedValue(undefined);
    const cancel = vi.spyOn(organizationsApi, "cancelInvitation").mockResolvedValue(undefined);
    vi.mocked(organizationsApi.listInvitations).mockResolvedValueOnce([invite]);
    organization.refresh.mockReset().mockResolvedValue([]);
    render(
      <QueryClientProvider client={new QueryClient()}>
        <OrganizationInvitations />
      </QueryClientProvider>
    );
    expect(await screen.findByText(invite.organizationName)).toBeInTheDocument();
    expect(accept).not.toHaveBeenCalled();
    expect(cancel).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole("button", { name: action }));
    await waitFor(() => expect(screen.queryByText(invite.organizationName)).not.toBeInTheDocument());
    if (action === "Accept") {
      expect(accept).toHaveBeenCalledWith(invite);
      expect(organization.refresh).toHaveBeenCalledOnce();
      expect(cancel).not.toHaveBeenCalled();
    } else {
      expect(cancel).toHaveBeenCalledWith(invite);
      expect(accept).not.toHaveBeenCalled();
      expect(organization.refresh).not.toHaveBeenCalled();
    }
  });

  it("leads from a person to the policies that reach them", async () => {
    renderSection(false);
    fireEvent.click(await screen.findByRole("button", { name: "Policies for Ana" }));
    expect(router.push).toHaveBeenCalledWith("/access/policies?who=user/ana");
  });

  it("moves the viewer to an organization they are still in when they leave", async () => {
    const removeMember = vi.spyOn(organizationsApi, "removeMember").mockResolvedValue(undefined);
    organization.refresh.mockReset().mockResolvedValue([{ id: "other", name: "Other" }]);
    organization.switchOrg.mockReset().mockResolvedValue(undefined);
    renderSection();

    fireEvent.click(await screen.findByRole("button", { name: "Remove Me" }));

    await waitFor(() => expect(organization.switchOrg).toHaveBeenCalledWith("other"));
    expect(removeMember).toHaveBeenCalledWith("org", "me");
    // The member list is off limits once they have left.
    expect(organizationsApi.listMembers).toHaveBeenCalledTimes(1);
  });

  it("stays put when someone else is removed", async () => {
    const removeMember = vi.spyOn(organizationsApi, "removeMember").mockResolvedValue(undefined);
    organization.switchOrg.mockReset();
    renderSection();

    fireEvent.click(await screen.findByRole("button", { name: "Remove Ana" }));

    await waitFor(() => expect(removeMember).toHaveBeenCalledWith("org", "ana"));
    await waitFor(() => expect(organizationsApi.listMembers).toHaveBeenCalledTimes(2));
    expect(organization.switchOrg).not.toHaveBeenCalled();
  });

  it("offers only invitations without access to someone who can't give any", async () => {
    permissions.set_policy = false;
    renderSection();

    expect(await screen.findByText("ana@example.com")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Remove Ana" })).not.toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "Invite Member" }));
    expect(screen.getByLabelText("Email")).toBeInTheDocument();
    expect(screen.queryByLabelText("Access")).not.toBeInTheDocument();
  });

  it("is read-only for a viewer who can't manage the organization", async () => {
    renderSection(false);

    expect(await screen.findByText("ana@example.com")).toBeInTheDocument();
    expect(screen.queryByRole("combobox")).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Invite Member" })).not.toBeInTheDocument();
    expect(organizationsApi.listInvitations).not.toHaveBeenCalled();
  });
});
