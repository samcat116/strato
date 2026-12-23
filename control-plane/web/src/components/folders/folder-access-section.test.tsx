import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { FolderAccessSection } from "./folder-access-section";

const mocks = vi.hoisted(() => ({
  permissions: {} as Record<string, boolean>,
  useFolderMembers: vi.fn(() => ({ data: undefined, isLoading: false, error: null })),
}));
vi.mock("@/lib/hooks", () => ({
  usePermissions: () => ({ permissions: mocks.permissions, isLoading: false }),
  useFolderMembers: mocks.useFolderMembers,
}));
vi.mock("@/components/role-grants", () => ({
  AddGroupDialog: ({ open }: { open: boolean }) => open && <p>Group dialog</p>,
  AddMemberDialog: ({ open }: { open: boolean }) => open && <p>Member dialog</p>,
  GroupGrantsTable: () => <p>Group grants</p>,
  MembersTable: () => <p>Member grants</p>,
}));

const renderWith = (permissions: Record<string, boolean>) => {
  mocks.permissions = permissions;
  render(<FolderAccessSection organizationId="org" folderId="folder" />);
};

describe("FolderAccessSection", () => {
  beforeEach(() => mocks.useFolderMembers.mockClear());
  afterEach(cleanup);

  it("lets someone grant access without being able to list it", () => {
    renderWith({ read_policy: false, set_policy: true });

    expect(screen.queryByText("Member grants")).not.toBeInTheDocument();
    expect(mocks.useFolderMembers).toHaveBeenCalledWith("org", "folder", false);
    fireEvent.click(screen.getByRole("button", { name: "Add Member" }));
    expect(screen.getByText("Member dialog")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "Grant Group" }));
    expect(screen.getByText("Group dialog")).toBeInTheDocument();
  });

  it("lists access without offering to change it", () => {
    renderWith({ read_policy: true, set_policy: false });

    expect(screen.getByText("Member grants")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Add Member" })).not.toBeInTheDocument();
  });
});
