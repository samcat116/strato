import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import type { ActionCheckItem } from "@/types/api";
import ProjectsPage from "./page";

const mocks = vi.hoisted(() => ({ allowed: new Set<string>() }));

const project = (id: string, organizationalUnitId?: string) => ({
  id,
  name: id,
  description: "",
  organizationalUnitId,
  path: "",
  defaultEnvironment: "development",
  environments: ["development"],
  vmCount: 1,
});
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
  useAuth: () => ({ user: { isSystemAdmin: false } }),
  useOrganization: () => ({ organizations: [], currentOrg: { id: "org", name: "Acme" } }),
}));
vi.mock("@/lib/hooks", () => {
  const mutation = () => ({ isPending: false, mutateAsync: vi.fn() });
  return {
    useProjectsForOrganization: () => ({
      data: [project("website"), project("api", "full")],
      isLoading: false,
      error: null,
    }),
    useHierarchy: () => ({
      data: {
        organization: {
          organizationalUnits: [folder("hidden"), folder("full", [{ id: "api", name: "api" }])],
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
    useCreateFolder: mutation,
    useUpdateFolder: mutation,
    useMoveFolder: mutation,
    useDeleteFolder: mutation,
    useCreateProject: mutation,
    useUpdateProject: mutation,
    useDeleteProject: mutation,
    useTransferProject: mutation,
  };
});

const renderAs = (...allowed: string[]) => {
  mocks.allowed = new Set(allowed);
  render(<ProjectsPage />);
};
const button = (name: string) => screen.queryByRole("button", { name });
/** The items in a row's menu, or null for a row without one. */
const menu = (name: string) => {
  const trigger = button(`More actions for ${name}`);
  if (!trigger) return null;
  fireEvent.pointerDown(trigger);
  return screen.getAllByRole("menuitem").map((item) => item.textContent);
};
const options = () => screen.getAllByRole("option").map((option) => option.textContent);

describe("ProjectsPage", () => {
  afterEach(() => {
    cleanup();
    window.history.replaceState(null, "", "/"); // The search is in the address.
  });

  it("lists folders and projects together, each project below its folder", () => {
    renderAs();

    const names = screen.getAllByRole("link").map((link) => link.getAttribute("href"));
    expect(names).toEqual([
      "/folders/full",
      "/projects/api",
      "/folders/hidden",
      "/projects/website",
    ]);
  });

  it("is read-only without permissions", () => {
    renderAs();

    for (const name of ["Create Project", "Create Folder", "Edit hidden", "Edit website"]) {
      expect(button(name)).not.toBeInTheDocument();
    }
    expect(menu("hidden")).toBeNull();
    expect(menu("website")).toBeNull();
  });

  it("shows where each search result is", () => {
    renderAs();
    fireEvent.change(screen.getByRole("searchbox"), { target: { value: "api" } });

    expect(screen.getAllByRole("link")).toHaveLength(1);
    expect(screen.getByText("full /")).toBeInTheDocument();
  });

  it("lets a folder's admin change it without a role on the organization", () => {
    renderAs(
      "folder:create@hidden",
      "project:create@hidden",
      "folder:update@hidden",
      "folder:delete@hidden"
    );

    expect(button("Edit hidden")).toBeInTheDocument();
    expect(button("Edit full")).not.toBeInTheDocument();
    // The top level is the organization's: neither add to it nor take from it.
    expect(button("Create Folder")).not.toBeInTheDocument();
    expect(button("Create Project")).not.toBeInTheDocument();
    expect(menu("hidden")).toEqual(["Create Project Here", "Create Folder Here", "Delete"]);
  });

  it("offers a move when the current location allows it too", () => {
    renderAs("folder:update@org", "folder:update@hidden");

    expect(menu("full")).toBeNull();
    expect(menu("hidden")).toEqual(["Move"]);
  });

  it("offers only locations that take a new folder", () => {
    renderAs("folder:create@org", "folder:create@full");
    fireEvent.click(button("Create Folder")!);

    expect(options()).toEqual(["Acme (top level)", "full"]);
  });

  it("starts a project in the folder whose menu it came from", () => {
    renderAs("project:create@hidden");
    menu("hidden");
    fireEvent.click(screen.getByRole("menuitem", { name: "Create Project Here" }));

    expect(screen.getByRole("combobox", { name: "Location" })).toHaveValue("hidden");
  });

  it("doesn't call a folder empty when its contents may be hidden", () => {
    renderAs("folder:delete@hidden");

    expect(screen.getByText("Nothing you can see")).toBeInTheDocument();
    expect(menu("hidden")).toEqual(["Delete"]);
  });

  it("doesn't delete a folder with something in it", () => {
    renderAs("folder:delete@full");
    menu("full");

    expect(screen.getByRole("menuitem", { name: "Delete (not empty)" })).toHaveAttribute(
      "aria-disabled",
      "true"
    );
  });

  it("allows editing a project without offering an unauthorized move", () => {
    renderAs("project:update@website");
    fireEvent.click(button("Edit website")!);

    expect(screen.getByRole("textbox", { name: "Name" })).toHaveValue("website");
    expect(screen.getByRole("combobox", { name: "Location" })).toBeDisabled();
  });

  it("offers only the permitted project actions", () => {
    renderAs("project:transfer@website");

    expect(button("Edit website")).not.toBeInTheDocument();
    expect(menu("website")).toEqual(["Transfer"]);
  });
});
