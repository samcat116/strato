import { cleanup, fireEvent, render, screen } from "@testing-library/react";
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

vi.mock("@/lib/hooks/use-label-keys", () => ({
  useLabelKeys: () => [],
  useOwnLabels: () => ({ isLoading: false, isError: false }),
}));
vi.mock("@/lib/hooks/use-permissions", () => ({ usePermissions: () => ({ permissions: {} }) }));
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
  useCreateFolder: () => ({ mutateAsync: vi.fn() }),
  useDeleteFolder: () => ({ mutateAsync: vi.fn() }),
  useUpdateFolder: () => ({ mutateAsync: vi.fn() }),
}));

const renderAs = (...allowed: string[]) => {
  mocks.allowed = new Set(allowed);
  render(<FoldersPage />);
};
const button = (name: string) => screen.queryByRole("button", { name });

describe("FoldersPage", () => {
  afterEach(cleanup);

  it("lets a folder's admin change it without a role on the organization", () => {
    renderAs(
      "folder:create@hidden",
      "folder:update@hidden",
      "folder:delete@hidden"
    );

    expect(button("Edit hidden")).toBeInTheDocument();
    expect(button("Delete hidden")).toBeInTheDocument();
    expect(button("Create folder in hidden")).toBeInTheDocument();
    expect(button("Edit full")).not.toBeInTheDocument();
    // The top level is the organization's: neither add to it nor take from it.
    expect(button("Create Folder")).not.toBeInTheDocument();
    expect(button("Move hidden")).not.toBeInTheDocument();
  });

  it("offers a move when the current location allows it too", () => {
    renderAs("folder:update@org", "folder:update@hidden");

    expect(button("Move hidden")).toBeInTheDocument();
    expect(button("Move full")).not.toBeInTheDocument();
  });

  it("offers only locations that take a new folder", () => {
    renderAs("folder:create@org", "folder:create@full");
    fireEvent.click(button("Create Folder")!);

    const places = screen
      .getAllByRole("option")
      .map((option) => option.textContent);
    expect(places).toEqual(["Acme (top level)", "full"]);
  });

  it("is read-only without folder permissions", () => {
    renderAs();

    expect(screen.getByRole("link", { name: "hidden" })).toBeInTheDocument();
    expect(button("Create Folder")).not.toBeInTheDocument();
    expect(button("Edit hidden")).not.toBeInTheDocument();
  });

  it("doesn't call a folder empty when its contents may be hidden", () => {
    renderAs("folder:delete@hidden", "folder:delete@full");

    expect(screen.getByText("Nothing you can see")).toBeInTheDocument();
    expect(button("Delete hidden")).toBeEnabled();
    expect(button("Delete full")).toBeDisabled();
  });
});
