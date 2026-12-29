import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { OlderRules } from "./older-rules";
import { PoliciesSection } from "./policies-section";
import { RolesSection } from "./roles-section";

const found = vi.hoisted(() => ({ roles: [] as object[], policies: [] as object[] }));

vi.mock("@/lib/hooks", () => {
  const change = () => ({ mutateAsync: vi.fn(), isPending: false });
  return {
    useRoles: () => ({ data: found.roles, isLoading: false, error: null }),
    usePolicies: () => ({ data: found.policies, isLoading: false, error: null }),
    useDeleteRole: change,
    useUpdatePolicy: change,
    useDeletePolicy: change,
  };
});

const builtIn = { id: "r-1", name: "viewer", managed: true, actions: ["vm:read"] };
const custom = { id: "r-2", name: "restarter", managed: false, actions: ["vm:restart"] };
const rule = { id: "p-1", name: "no-deletes", effect: "forbid", enabled: true };
const here = { ownerType: "project", ownerId: "p-1", canManage: true, embedded: true } as const;

afterEach(() => {
  cleanup();
  found.roles = [];
  found.policies = [];
});

describe("rules from before policies", () => {
  it("says nothing where there are none", () => {
    found.roles = [builtIn];
    const { container } = render(
      <>
        <OlderRules organizationId="o-1" />
        <RolesSection {...here} />
        <PoliciesSection {...here} />
      </>
    );
    expect(container.textContent).toBe("");
  });

  it("points to the ones that still apply", () => {
    found.roles = [builtIn, custom];
    found.policies = [rule, { ...rule, id: "p-2" }];
    render(<OlderRules organizationId="o-1" />);
    expect(screen.getByRole("link", { name: "1 custom role" }).getAttribute("href")).toBe("/access/roles");
    expect(screen.getByRole("link", { name: "2 custom Cedar policies" }).getAttribute("href")).toBe(
      "/access/custom-policies"
    );
  });

  it("lets people change and delete them, and add none", () => {
    found.roles = [builtIn, custom];
    found.policies = [rule];
    render(
      <>
        <RolesSection {...here} />
        <PoliciesSection {...here} />
      </>
    );
    expect(screen.queryByText("viewer")).toBeNull();
    for (const name of ["restarter", "no-deletes"]) {
      expect(screen.getByRole("button", { name: `Edit ${name}` })).toBeTruthy();
      expect(screen.getByRole("button", { name: `Delete ${name}` })).toBeTruthy();
    }
    expect(screen.queryByRole("button", { name: /Create/ })).toBeNull();
  });
});
