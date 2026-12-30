import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import DashboardLayout from "./layout";

const state = vi.hoisted(() => ({ pathname: "/dashboard", isSystemAdmin: true }));
const router = vi.hoisted(() => ({ replace: vi.fn() }));

vi.mock("next/navigation", () => ({
  usePathname: () => state.pathname,
  useRouter: () => router,
}));
vi.mock("@/components/layout", () => ({ Header: () => null, Sidebar: () => null }));
vi.mock("@/components/vms", () => ({ MutationWatcher: () => null }));
vi.mock("@/providers", () => ({
  useAuth: () => ({ user: state, isAuthenticated: true, isLoading: false }),
  useOrganization: () => ({ organizations: [], isLoading: false }),
}));

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

it.each([
  { pathname: "/admin/users", isSystemAdmin: true, opens: true },
  { pathname: "/settings/organization", isSystemAdmin: true, opens: true },
  { pathname: "/dashboard", isSystemAdmin: true, opens: false },
  { pathname: "/admin/users", isSystemAdmin: false, opens: false },
])("without an organization: $pathname, system admin $isSystemAdmin", ({ opens, ...viewer }) => {
  Object.assign(state, viewer);
  render(<DashboardLayout>page</DashboardLayout>);
  expect(!!screen.queryByText("page")).toBe(opens);
  expect(router.replace.mock.calls).toEqual(opens ? [] : [["/onboarding"]]);
});
