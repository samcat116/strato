import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import type { ActionCheckItem } from "@/types/api";
import FoldersPage from "./page";

const mocks = vi.hoisted(() => ({ allowed: new Set<string>() }));
const folder = (id: string, projects: unknown[] = []) => ({
  id,
  name: id,
  description: "",
  path: "",
  depth: 0,
  childOUs: [],
  projects,
  quotas: [],
});

vi.mock("@/providers", () => ({
  useOrganization: () => ({ currentOrg: { id: "org", name: "Acme" } }),
}));
vi.mock("@/lib/hooks", () => ({
  useHierarchy: () => ({
    data: {
      organization: {
        organizationalUnits: [folder("hidden"), folder("full", [{ id: "p", name: "p" }])],
      },
    },
    isLoading: false,
    error: null,
  }),
  usePermissions: (checks: ActionCheckItem[]) => ({
    permissions: Object.fromEntries(
      checks.map((check) => [check.key, mocks.allowed.has(`${check.action}@${check.node.id}`)])
    ),
  }),
  useDeleteFolder: () => ({ mutateAsync: vi.fn() }),
}));

const renderAs = (...allowed: string[]) => {
  mocks.allowed = new Set(allowed);
  render(<FoldersPage />);
};
const button = (name: string) => screen.queryByRole("button", { name });

describe("FoldersPage", () => {
  afterEach(cleanup);

  it("offers a change only when both the organization and the folder allow it", () => {
    renderAs(
      "folder:update@org",
      "folder:update@hidden",
      "folder:delete@hidden",
      "folder:create@org"
    );

    expect(button("Edit hidden")).toBeInTheDocument();
    expect(button("Move hidden")).toBeInTheDocument();
    expect(button("Edit full")).not.toBeInTheDocument();
    expect(button("Delete hidden")).not.toBeInTheDocument();
    // The top level is the organization itself, so its answer is enough there.
    expect(button("Create Folder")).toBeInTheDocument();
    expect(button("Create folder in hidden")).not.toBeInTheDocument();
  });

  it("is read-only without folder permissions", () => {
    renderAs();

    expect(screen.getByRole("link", { name: "hidden" })).toBeInTheDocument();
    expect(button("Create Folder")).not.toBeInTheDocument();
    expect(button("Edit hidden")).not.toBeInTheDocument();
  });

  it("doesn't call a folder empty when its contents may be hidden", () => {
    renderAs("folder:delete@org", "folder:delete@hidden", "folder:delete@full");

    expect(screen.getByText("Nothing you can see")).toBeInTheDocument();
    expect(button("Delete hidden")).toBeEnabled();
    expect(button("Delete full")).toBeDisabled();
  });
});
