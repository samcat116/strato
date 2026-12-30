import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { flattenNav, navTree, pageTitle, visibleNav } from "./nav";
import { SidebarSection } from "./sidebar";

let pathname = "/vms";

vi.mock("next/navigation", () => ({
  usePathname: () => pathname,
}));

describe("the System section", () => {
  const hrefs = (isSystemAdmin: boolean) =>
    flattenNav(visibleNav(isSystemAdmin)).map(({ href }) => href);

  it("is only for system administrators", () => {
    expect(visibleNav(true).at(-1)?.label).toBe("System");
    expect(visibleNav(false).map(({ label }) => label)).not.toContain("System");
  });

  it("holds every page that others can't open", () => {
    const hidden = hrefs(true).filter((href) => !hrefs(false).includes(href));
    expect(hidden).toEqual(hrefs(true).filter((href) => href?.startsWith("/admin/")));
    expect(hrefs(false)).toContain("/access/audit");
  });
});

describe("SidebarSection", () => {
  afterEach(() => {
    cleanup();
    pathname = "/vms";
  });

  it("resets a manual collapse after navigation and reveals the active route", () => {
    const compute = navTree.find((item) => item.label === "Compute")!;
    const { rerender } = render(<SidebarSection item={compute} />);

    expect(screen.getByRole("link", { name: "Virtual Machines" })).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "Collapse Compute" }));
    expect(screen.queryByRole("link", { name: "Virtual Machines" })).toBeNull();

    pathname = "/dashboard";
    rerender(<SidebarSection item={compute} />);
    expect(screen.queryByRole("link", { name: "Virtual Machines" })).toBeNull();

    pathname = "/vms";
    rerender(<SidebarSection item={compute} />);
    expect(screen.getByRole("link", { name: "Virtual Machines" })).toBeVisible();
  });
});

it("shows a folder's page as part of Projects", () => {
  pathname = "/folders/platform";
  render(<SidebarSection item={navTree.find((item) => item.label === "Access")!} />);

  expect(screen.getByRole("link", { name: "Projects" })).toHaveClass("font-semibold");
  cleanup();
  pathname = "/vms";
});

it.each(["/access/roles", "/access/custom-policies"])("titles %s as part of Policies", (path) => {
  expect(pageTitle(path)).toBe("Policies");
});
