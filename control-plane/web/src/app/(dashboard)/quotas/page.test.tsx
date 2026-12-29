import { cleanup, render, screen, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import type { ActionCheckItem } from "@/types/api";
import QuotasPage from "./page";

const mocks = vi.hoisted(() => ({ allowed: new Set<string>() }));

vi.mock("@/providers", () => ({
  useOrganization: () => ({ currentOrg: { id: "org", name: "Acme" } }),
}));
vi.mock("@/components/quotas", () => ({ QuotaCard: () => null, QuotaDialog: () => null }));
vi.mock("@/components/quotas/resource-reports", () => ({ ResourceReport: () => null }));
vi.mock("@/lib/hooks", () => ({
  useHierarchy: () => ({
    data: {
      organization: {
        id: "org",
        name: "Acme",
        quotas: [],
        projects: [{ id: "project", name: "Website", quotas: [], environments: [] }],
        organizationalUnits: [
          { id: "folder", name: "Research", quotas: [], projects: [], childOUs: [] },
        ],
      },
    },
    isLoading: false,
    error: null,
  }),
  usePermissions: (checks: ActionCheckItem[]) => ({
    permissions: Object.fromEntries(
      checks.map((check) => [
        check.key,
        check.action === "quota:manage" &&
          mocks.allowed.has(`${check.node.type}:${check.node.id}`),
      ])
    ),
  }),
  useDeleteQuota: () => ({ mutateAsync: vi.fn() }),
  quotaErrorMessage: vi.fn(),
}));

/** The scopes that offer to create a quota. */
const manageable = (...allowed: string[]) => {
  mocks.allowed = new Set(allowed);
  render(<QuotasPage />);
  return ["Acme", "Research", "Website"].filter((name) => {
    const header = screen.getByText(name).closest<HTMLElement>('[data-slot="card-header"]')!;
    return within(header).queryByRole("button", { name: "Create Quota" });
  });
};

describe("QuotasPage", () => {
  afterEach(cleanup);

  it.each([
    [["organization:org"], ["Acme"]],
    [["organizational_unit:folder"], []],
    [["organization:org", "organizational_unit:folder"], ["Acme", "Research"]],
    [["project:project"], ["Website"]],
  ])("with quota:manage on %j offers changes on %j", (allowed, expected) => {
    expect(manageable(...allowed)).toEqual(expected);
  });
});
