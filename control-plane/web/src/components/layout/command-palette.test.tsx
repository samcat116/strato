import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import type { ReactNode } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { hierarchyApi } from "@/lib/api/hierarchy";
import { CommandPalette, movePaletteSelection } from "./command-palette";

const { push, switchOrg } = vi.hoisted(() => ({ push: vi.fn(), switchOrg: vi.fn() }));
vi.mock("next/navigation", () => ({
  useRouter: () => ({ push }),
}));

vi.mock("@/providers", () => ({
  useAuth: () => ({ user: { isSystemAdmin: false } }),
  useOrganization: () => ({
    currentOrg: { id: "org-1", name: "Example" },
    organizations: [
      { id: "org-1", name: "Example" },
      { id: "org-2", name: "Second" },
      { id: "org-3", name: "Third" },
      { id: "org-4", name: "Fourth" },
      { id: "org-5", name: "Fifth" },
    ],
    switchOrg,
    isLoading: false,
  }),
}));

vi.mock("@/lib/api/hierarchy", () => ({
  hierarchyApi: { search: vi.fn() },
}));

const searchHierarchy = vi.mocked(hierarchyApi.search);
let queryClient: QueryClient;

function wrapper({ children }: { children: ReactNode }) {
  return (
    <QueryClientProvider client={queryClient}>{children}</QueryClientProvider>
  );
}

describe("command palette", () => {
  beforeEach(() => {
    searchHierarchy.mockReset();
    queryClient = new QueryClient({
      defaultOptions: { queries: { retry: false } },
    });
  });
  afterEach(cleanup);

  it("never moves keyboard selection outside the available results", () => {
    expect(movePaletteSelection(0, "next", 0)).toBe(0);
    expect(movePaletteSelection(9, "previous", 2)).toBe(0);
    expect(movePaletteSelection(-1, "next", 2)).toBe(1);
    expect(movePaletteSelection(1, "next", 2)).toBe(1);
  });

  it("opens a VM matched by description in its own organization", async () => {
    searchHierarchy.mockImplementation(async (organizationId, query) => ({
      query,
      organizationId,
      totalResults: 1,
      results:
        organizationId === "org-2"
          ? [{ type: "vm", id: "vm2", name: "Test host", description: "web server", path: "" }]
          : [],
    }));
    render(<CommandPalette />, { wrapper });
    fireEvent.click(screen.getByRole("button", { name: "Open search" }));
    fireEvent.click(screen.getByLabelText("Search all organizations"));
    fireEvent.change(screen.getByRole("combobox"), { target: { value: "server" } });
    fireEvent.click(await screen.findByRole("option", { name: /Test host.*Second/ }));
    await waitFor(() => expect(push).toHaveBeenCalledWith("/vms/vm2"));
    expect(switchOrg).toHaveBeenCalledWith("org-2");
    expect(switchOrg.mock.invocationCallOrder[0]).toBeLessThan(push.mock.invocationCallOrder[0]);
  });

  it("caps description matches across organizations at twelve options", async () => {
    searchHierarchy.mockImplementation(async (organizationId, query) => ({
      query,
      organizationId,
      totalResults: 8,
      results: Array.from({ length: 8 }, (_, i) => ({
        type: "vm" as const, id: String(i), name: "Host " + i, description: query, path: "",
      })),
    }));
    render(<CommandPalette />, { wrapper });
    fireEvent.click(screen.getByRole("button", { name: "Open search" }));
    fireEvent.click(screen.getByLabelText("Search all organizations"));
    fireEvent.change(screen.getByRole("combobox"), { target: { value: "fleetmatch" } });
    expect(await screen.findAllByRole("option")).toHaveLength(12);
    expect(screen.getAllByRole("option", { name: /Second/ })).toHaveLength(4);
  });

  it("shows early matches while a later batch is pending and promotes its exact match", async () => {
    const lastBatch = Promise.withResolvers<void>();
    searchHierarchy.mockImplementation(async (organizationId, query) => {
      const results = Array.from({ length: 12 }, (_, i) => ({
        type: i < 6 ? "organizational_unit" : "project",
        id: String(i),
        name: "Resource " + i,
        description: query,
        path: "",
      }));
      if (organizationId === "org-5") await lastBatch.promise;
      const exact = { type: "vm", id: "vm", name: "Web-01", description: "", path: "" };
      const items = organizationId === "org-5" ? [...results, exact] : results;
      return { organizationId, query, totalResults: items.length, results: items };
    });
    render(<CommandPalette />, { wrapper });
    fireEvent.click(screen.getByRole("button", { name: "Open search" }));
    fireEvent.click(screen.getByLabelText("Search all organizations"));
    fireEvent.change(screen.getByRole("combobox"), { target: { value: "web-01" } });
    expect(await screen.findAllByRole("option")).toHaveLength(12);
    expect(screen.getByRole("listbox")).toHaveAttribute("aria-busy", "true");
    lastBatch.resolve();
    await screen.findByRole("option", { name: /Web-01/ });
    const options = screen.getAllByRole("option");
    expect(options).toHaveLength(12);
    expect(options[0]).toHaveTextContent("Web-01");
    expect(options[0]).toHaveTextContent("Fifth");
  });

  it("restarts a cancelled search instead of treating partial results as complete", async () => {
    let pending: AbortSignal | undefined;
    searchHierarchy.mockImplementation(async (organizationId, query, _type, signal) => {
      if (organizationId === "org-5" && !pending) {
        pending = signal;
        await new Promise<never>((_, reject) => {
          signal?.addEventListener("abort", () => reject(signal.reason), { once: true });
        });
      }
      const results = [{ type: "vm", id: "vm", name: "Host", description: query, path: "" }];
      return { organizationId, query, results, totalResults: 1 };
    });
    render(<CommandPalette />, { wrapper });
    fireEvent.click(screen.getByRole("button", { name: "Open search" }));
    fireEvent.click(screen.getByLabelText("Search all organizations"));
    const input = screen.getByRole("combobox");
    fireEvent.change(input, { target: { value: "fleetmatch" } });
    expect(await screen.findAllByRole("option")).toHaveLength(4);
    fireEvent.change(input, { target: { value: "" } });
    expect(pending?.aborted).toBe(true);
    fireEvent.change(input, { target: { value: "fleetmatch" } });
    expect(await screen.findByRole("option", { name: /Host.*Fifth/ })).toBeVisible();
  });

  it("reports a timed-out organization and continues to the next batch", async () => {
    const deadline = new AbortController();
    const timeout = vi.spyOn(AbortSignal, "timeout").mockReturnValueOnce(deadline.signal);
    try {
      searchHierarchy.mockImplementation(async (organizationId, query, _type, signal) => {
        if (organizationId === "org-1") {
          await new Promise<never>((_, reject) => {
            signal?.addEventListener("abort", () => reject(signal.reason), { once: true });
          });
        }
        const results = organizationId === "org-5"
          ? [{ type: "vm", id: "vm5", name: "Later host", description: query, path: "" }]
          : [];
        return { organizationId, query, results, totalResults: results.length };
      });
      render(<CommandPalette />, { wrapper });
      fireEvent.click(screen.getByRole("button", { name: "Open search" }));
      fireEvent.click(screen.getByLabelText("Search all organizations"));
      fireEvent.change(screen.getByRole("combobox"), { target: { value: "fleetmatch" } });
      await waitFor(() => expect(searchHierarchy).toHaveBeenCalledTimes(4));
      deadline.abort();
      expect(await screen.findByRole("alert")).toHaveTextContent("Search failed for Example");
      expect(await screen.findByRole("option", { name: /Later host.*Fifth/ })).toBeVisible();
      expect(screen.getByRole("listbox")).toHaveAttribute("aria-busy", "false");
    } finally {
      timeout.mockRestore();
    }
  });

  it("reports a resource-search failure without hiding page results", async () => {
    searchHierarchy.mockRejectedValue(new Error("Control plane unavailable"));
    render(<CommandPalette />, { wrapper });

    fireEvent.click(screen.getByRole("button", { name: "Open search" }));
    const input = await screen.findByRole("combobox", {
      name: "Search pages and resources",
    });
    fireEvent.change(input, { target: { value: "zz" } });

    expect(await screen.findByRole("alert")).toHaveTextContent(
      "Resource search failed"
    );
    expect(screen.getByRole("listbox", { name: "Search results" })).toBeVisible();
    await waitFor(() => expect(searchHierarchy).toHaveBeenCalledOnce());
  });
});
