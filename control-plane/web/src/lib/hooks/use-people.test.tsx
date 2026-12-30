import { renderHook } from "@testing-library/react";
import { beforeEach, expect, it, vi } from "vitest";
import { usePeople } from "./use-people";

const viewer = vi.hoisted(() => ({ isSystemAdmin: false }));
const { useUsers, useOrganizationMembers } = vi.hoisted(() => ({
  useUsers: vi.fn(() => ({ data: ["everyone"], isError: false })),
  useOrganizationMembers: vi.fn(() => ({ data: ["members"], isError: false })),
}));

vi.mock("@/providers", () => ({ useAuth: () => ({ user: viewer }) }));
vi.mock("./use-users", () => ({ useUsers }));
vi.mock("./use-organization-members", () => ({ useOrganizationMembers }));

beforeEach(() => vi.clearAllMocks());

it("knows every account for a system admin, and else the organization's members", () => {
  viewer.isSystemAdmin = false;
  expect(renderHook(() => usePeople("org")).result.current.data).toEqual(["members"]);
  expect(useUsers).toHaveBeenCalledWith(false);
  expect(useOrganizationMembers).toHaveBeenCalledWith("org");

  viewer.isSystemAdmin = true;
  expect(renderHook(() => usePeople("org")).result.current.data).toEqual(["everyone"]);
  expect(useOrganizationMembers).toHaveBeenLastCalledWith("");
});
