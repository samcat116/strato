import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { confirmAction } from "@/providers/confirmation-provider";
import { WorkloadRegistrationsPageContent } from "./workload-registrations-page";

const registrations = vi.hoisted(() => ({ list: vi.fn(), create: vi.fn(), delete: vi.fn() }));
const identity = vi.hoisted(() => ({ overview: vi.fn(), hosts: vi.fn() }));

vi.mock("@/lib/api/platform-services", async (original) => ({
  ...(await original<object>()),
  workloadRegistrationsApi: registrations,
}));
vi.mock("@/lib/api/workload-identity", () => ({ workloadIdentityApi: identity }));
vi.mock("@/lib/api/organizations", () => ({
  organizationsApi: {
    listAll: async () => [
      { id: "org-1", name: "Northwind" },
      { id: "org-2", name: "Contoso" },
    ],
  },
}));
vi.mock("@/providers/confirmation-provider", () => ({ confirmAction: vi.fn() }));

beforeEach(() => {
  registrations.list.mockResolvedValue([
    { id: "r-1", kind: "workload", spiffeId: "spiffe://a/billing", organizationId: "org-2" },
    { id: "r-2", kind: "workload", spiffeId: "spiffe://a/vm/1", vmId: "vm-1", displayName: "db-1" },
    { id: "r-3", kind: "agent", spiffeId: "spiffe://a/agent/host-1", agentName: "host-1" },
  ]);
  vi.mocked(confirmAction).mockResolvedValue(true);
});
afterEach(() => {
  cleanup();
  vi.resetAllMocks();
  window.history.replaceState(null, "", "/");
});

function renderPage() {
  render(
    <QueryClientProvider
      client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}
    >
      <WorkloadRegistrationsPageContent />
    </QueryClientProvider>
  );
}

const row = async (text: string) => {
  const cell = await screen.findByText(text);
  return within(cell.closest("tr")!);
};

describe("the Workload Registrations page", () => {
  it("lists the machines of every organization", async () => {
    renderPage();
    expect(await (await row("spiffe://a/billing")).findByText("Contoso")).toBeVisible();
    expect((await row("db-1")).getByText("VM")).toBeVisible();
    expect(screen.getByRole("link", { name: "db-1" })).toHaveAttribute("href", "/vms/vm-1");
  });

  it("shows one kind at a time, a guest apart from other workloads", async () => {
    renderPage();
    await screen.findByText("db-1");
    fireEvent.change(screen.getByLabelText("Kind"), { target: { value: "workload" } });
    expect(screen.getByText("spiffe://a/billing")).toBeVisible();
    expect(screen.queryByText("db-1")).not.toBeInTheDocument();
  });

  it("registers a workload in the chosen organization", async () => {
    registrations.create.mockResolvedValue({ id: "r-4" });
    renderPage();
    const open = await screen.findByRole("button", { name: "Register Workload" });
    await waitFor(() => expect(open).toBeEnabled());
    fireEvent.click(open);
    const dialog = within(screen.getByRole("dialog"));
    fireEvent.change(dialog.getByLabelText("Organization"), { target: { value: "org-2" } });
    fireEvent.change(dialog.getByLabelText("SPIFFE ID"), {
      target: { value: "spiffe://example.org/worker" },
    });
    fireEvent.click(dialog.getByRole("button", { name: "Register Workload" }));
    await waitFor(() =>
      expect(registrations.create.mock.calls[0]?.[0]).toMatchObject({
        organizationId: "org-2",
        spiffeId: "spiffe://example.org/worker",
      })
    );
  });

  it("revokes a guest's identity after saying that it is for good, but not an agent's", async () => {
    renderPage();
    fireEvent.click((await row("db-1")).getByRole("button", { name: "Revoke db-1" }));
    await waitFor(() => expect(registrations.delete.mock.calls[0]?.[0]).toBe("r-2"));
    expect(confirmAction).toHaveBeenCalledWith(
      expect.objectContaining({ description: expect.stringContaining("can't get another identity") })
    );
    expect((await row("host-1")).queryByRole("button")).not.toBeInTheDocument();
  });

  it("asks SPIRE only when its tab is open", async () => {
    identity.overview.mockResolvedValue({ enabled: false, entries: [], nodeAttestation: [] });
    identity.hosts.mockResolvedValue([]);
    renderPage();
    await screen.findByText("db-1");
    expect(identity.overview).not.toHaveBeenCalled();
    fireEvent.mouseDown(screen.getByRole("tab", { name: "SPIRE and Hosts" }));
    expect(await screen.findByText("Not set up")).toBeVisible();
  });
});
