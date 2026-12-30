import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import type { ReactNode } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { organizationsApi } from "@/lib/api/organizations";
import AuditPage from "./audit/page";
import GovernancePage from "./governance/page";
import OrganizationsPage from "./organizations/page";
import WorkloadRegistrationsPage from "./workload-registrations/page";

const state = vi.hoisted(() => ({ isSystemAdmin: true }));
const { redirect, auditLog } = vi.hoisted(() => ({
  redirect: vi.fn((to: string) => {
    throw new Error(`redirect to ${to}`);
  }),
  auditLog: vi.fn(() => null),
}));

vi.mock("next/navigation", () => ({ redirect }));
vi.mock("@/components/audit/audit-log-card", () => ({ AuditLogCard: auditLog }));
vi.mock("@/lib/api/organizations", () => ({ organizationsApi: { listAll: vi.fn() } }));
vi.mock("@/providers", () => ({
  useAuth: () => ({ user: { isSystemAdmin: state.isSystemAdmin }, isLoading: false }),
  useOrganization: () => ({ organizations: [{ id: "org-1", name: "Northwind" }], refresh: vi.fn() }),
}));

function renderPage(page: ReactNode) {
  render(
    <QueryClientProvider
      client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}
    >
      {page}
    </QueryClientProvider>
  );
}

beforeEach(() => {
  state.isSystemAdmin = true;
  vi.mocked(organizationsApi.listAll).mockResolvedValue([
    { id: "org-1", name: "Northwind", description: "", createdAt: "2026-12-01T00:00:00Z" },
    { id: "org-2", name: "Contoso", description: "Retail", createdAt: "2026-12-02T00:00:00Z" },
  ]);
});
afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("the pages of the System section", () => {
  it("list every organization, and mark the viewer's own", async () => {
    renderPage(<OrganizationsPage />);
    expect(await screen.findByRole("link", { name: "Contoso" })).toHaveAttribute(
      "href",
      "/settings/organization?id=org-2"
    );
    expect(screen.getAllByText("Member")).toHaveLength(1);
  });

  it("narrow the installation's audit log to any organization", async () => {
    renderPage(<AuditPage />);
    expect(auditLog).toHaveBeenLastCalledWith(
      { scope: { trail: "installation", organizationId: undefined } },
      undefined
    );
    await screen.findByRole("option", { name: "Contoso" });
    fireEvent.change(screen.getByLabelText("Organization"), { target: { value: "org-2" } });
    expect(auditLog).toHaveBeenLastCalledWith(
      { scope: { trail: "installation", organizationId: "org-2" } },
      undefined
    );
  });

  it("send others from the old audit address to their organization's log", () => {
    state.isSystemAdmin = false;
    expect(() => renderPage(<AuditPage />)).toThrow("redirect to /access/audit");
  });

  it("ask for nothing on behalf of others", () => {
    state.isSystemAdmin = false;
    for (const page of [<OrganizationsPage key="o" />, <GovernancePage key="g" />, <WorkloadRegistrationsPage key="w" />]) {
      renderPage(page);
      expect(screen.getByText(/You need system administrator rights/)).toBeVisible();
      cleanup();
    }
    expect(organizationsApi.listAll).not.toHaveBeenCalled();
  });
});
