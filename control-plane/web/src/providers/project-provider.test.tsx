import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { hydrateRoot } from "react-dom/client";
import { renderToString } from "react-dom/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ProjectProvider, useProjectContext } from "./project-provider";

const organization = vi.hoisted(() => ({ id: "org-1", name: "Acme" }));
vi.mock("./organization-provider", () => ({
  useOrganization: () => ({ currentOrg: { ...organization } }),
}));
vi.mock("@/lib/hooks/use-projects", () => ({
  useProjectsForOrganization: () => ({
    data: [
      { id: "beta", name: "Beta" },
      { id: "alpha", name: "Alpha" },
    ],
    isLoading: false,
  }),
}));

const STORAGE_KEY = "strato.selectedProject.org-1";

function Probe() {
  const { currentProject, switchProject } = useProjectContext();
  return (
    <>
      <p>current: {currentProject?.name}</p>
      <button onClick={() => switchProject("alpha")}>Alpha</button>
    </>
  );
}

const app = (
  <ProjectProvider initialOrganizationId="org-1">
    <Probe />
  </ProjectProvider>
);

beforeEach(() => {
  window.localStorage.clear();
  organization.id = "org-1";
});
afterEach(cleanup);

describe("ProjectProvider", () => {
  it("hydrates cleanly and then applies the remembered project", async () => {
    window.localStorage.setItem(STORAGE_KEY, "beta");
    const container = document.createElement("div");
    container.innerHTML = renderToString(app);
    expect(container.textContent).toContain("current: Alpha");

    const onRecoverableError = vi.fn();
    const root = await act(async () =>
      hydrateRoot(container, app, { onRecoverableError })
    );

    expect(onRecoverableError).not.toHaveBeenCalled();
    expect(container.textContent).toContain("current: Beta");
    act(() => root.unmount());
  });

  it("remembers a switch and ignores one made in another tab", () => {
    window.localStorage.setItem(STORAGE_KEY, "beta");
    const view = render(app);
    expect(screen.getByText("current: Beta")).toBeInTheDocument();

    window.localStorage.setItem(STORAGE_KEY, "alpha");
    view.rerender(app);
    expect(screen.getByText("current: Beta")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "Alpha" }));
    expect(screen.getByText("current: Alpha")).toBeInTheDocument();
    expect(window.localStorage.getItem(STORAGE_KEY)).toBe("alpha");
  });

  it("returns to each organization's latest choice", () => {
    window.localStorage.setItem(STORAGE_KEY, "beta");
    const view = render(app);
    const switchOrganization = (id: string) => {
      organization.id = id;
      view.rerender(
        <ProjectProvider initialOrganizationId="org-1">
          <Probe />
        </ProjectProvider>
      );
    };

    fireEvent.click(screen.getByRole("button", { name: "Alpha" }));
    switchOrganization("org-2");
    fireEvent.click(screen.getByRole("button", { name: "Alpha" }));
    switchOrganization("org-1");

    expect(screen.getByText("current: Alpha")).toBeInTheDocument();
  });
});
