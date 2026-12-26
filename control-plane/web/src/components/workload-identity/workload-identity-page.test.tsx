import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { WorkloadIdentity } from "@/types/api";
import { WorkloadIdentityPageContent } from "./workload-identity-page";

const state = vi.hoisted(() => ({
  isSystemAdmin: false,
  allowed: true,
  identities: [] as unknown[],
}));
const api = vi.hoisted(() => ({
  list: vi.fn(),
  issuer: vi.fn(),
  hosts: vi.fn(),
  overview: vi.fn(),
  setCertificate: vi.fn(),
}));
const accounts = vi.hoisted(() => ({
  create: vi.fn(),
  createRegistration: vi.fn(),
  setProjectRole: vi.fn(),
}));

vi.mock("@/providers", () => ({
  useAuth: () => ({ user: { isSystemAdmin: state.isSystemAdmin } }),
  useOrganization: () => ({ currentOrg: { id: "org-1", name: "Northwind" }, isLoading: false }),
}));
vi.mock("@/lib/hooks", async (original) => ({
  ...(await original<object>()),
  usePermissions: (checks: { key: string }[]) => ({
    permissions: Object.fromEntries(checks.map(({ key }) => [key, state.allowed])),
    isLoading: false,
    error: null,
    refetch: vi.fn(),
  }),
}));
vi.mock("@/lib/hooks/use-projects", async (original) => ({
  ...(await original<object>()),
  useProjectsForOrganization: () => ({ data: [{ id: "project-1", name: "web" }] }),
}));
vi.mock("@/lib/api/workload-identity", () => ({ workloadIdentityApi: api }));
vi.mock("@/lib/api/platform-services", async (original) => {
  const actual = await original<typeof import("@/lib/api/platform-services")>();
  return { ...actual, serviceAccountsApi: { ...actual.serviceAccountsApi, ...accounts } };
});

const identity = (name: string, over: Partial<WorkloadIdentity>) =>
  ({
    id: name,
    name,
    kind: "vm",
    group: "access",
    resourceId: name,
    projectId: "project-1",
    projectName: "web",
    roles: [],
    spiffeIds: [{ registrationId: name, spiffeId: `spiffe://strato.example/vm/${name}` }],
    certificateNameOutdated: false,
    guestIdentityEnabled: true,
    ...over,
  }) as WorkloadIdentity;

const viewer = {
  nodeType: "project" as const,
  nodeId: "project-1",
  nodeName: "web",
  roleId: "role-viewer",
  roleName: "viewer",
};

beforeEach(() => {
  Object.assign(state, {
    isSystemAdmin: false,
    allowed: true,
    identities: [
      identity("runner", { roles: [viewer] }),
      identity("db-1", { group: "certificate", certificateSpiffeId: "spiffe://org/vm/db-1" }),
      identity("plain", { group: "idle" }),
    ],
  });
  api.list.mockImplementation(
    async (_: string, filters: { id?: string; includeIdle?: boolean }) => {
      const all = state.identities as WorkloadIdentity[];
      const items = all.filter((item) =>
        filters.id ? item.id === filters.id : filters.includeIdle || item.group !== "idle"
      );
      return {
        items,
        total: items.length,
        limit: 100,
        offset: 0,
        counts: { access: 1, certificate: 1, unused: 0, idle: 1 },
      };
    }
  );
  api.issuer.mockResolvedValue({ available: false, guests: 0 });
});
afterEach(() => {
  cleanup();
  vi.resetAllMocks();
});

function renderPage() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  render(
    <QueryClientProvider client={client}>
      <WorkloadIdentityPageContent />
    </QueryClientProvider>
  );
}

const details = () => within(screen.getByRole("complementary", { name: "Identity details" }));

describe("the Workload Identity page", () => {
  it("lists what has access first and keeps idle guests to a count", async () => {
    renderPage();
    expect(await screen.findByRole("heading", { name: /Has access to Strato/ })).toBeVisible();
    expect(details().getByRole("heading", { name: "runner" })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /plain/ })).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "Show it" }));
    expect(await screen.findByRole("button", { name: /plain/ })).toBeInTheDocument();
  });

  it("keeps the details open when a change moves the identity off the list", async () => {
    api.setCertificate.mockImplementation(async () => {
      state.identities = [identity("db-1", { group: "idle" })];
    });
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: /db-1/ }));
    fireEvent.click(details().getByRole("switch", { name: "Certificate" }));

    await waitFor(() =>
      expect(screen.queryByRole("button", { name: /db-1/ })).not.toBeInTheDocument()
    );
    expect(await details().findByRole("heading", { name: "db-1" })).toBeInTheDocument();
    expect(api.setCertificate).toHaveBeenCalledWith(
      expect.objectContaining({ id: "db-1" }),
      false
    );
  });

  it("explains why certificates can't be turned on", async () => {
    renderPage();
    expect(
      await screen.findByText("This installation has no key service to sign certificates.")
    ).toBeInTheDocument();
    expect(details().getByRole("switch", { name: "Certificate" })).toBeDisabled();
  });

  it("shows organization administrators only their own issuer", async () => {
    renderPage();
    fireEvent.mouseDown(await screen.findByRole("tab", { name: "Issuers" }));
    expect(await screen.findByText("Northwind's certificates")).toBeInTheDocument();
    expect(screen.queryByText("Strato's own names")).not.toBeInTheDocument();
    expect(api.overview).not.toHaveBeenCalled();
    expect(api.hosts).not.toHaveBeenCalled();
  });

  it("shows nothing to someone who may not read the organization's access", () => {
    state.allowed = false;
    renderPage();
    expect(screen.getByText(/You need to be an administrator of Northwind/)).toBeInTheDocument();
    expect(api.list).not.toHaveBeenCalled();
  });

  it("goes on from the step that failed when connecting a workload", async () => {
    accounts.create.mockResolvedValue({ id: "account-1", name: "nightly" });
    accounts.createRegistration
      .mockRejectedValueOnce(new Error("already registered"))
      .mockResolvedValue({});
    accounts.setProjectRole.mockResolvedValue({});
    renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "Connect a Workload" }));
    fireEvent.change(screen.getByLabelText("Name"), { target: { value: "nightly" } });
    fireEvent.change(screen.getByLabelText("SPIFFE ID"), { target: { value: "spiffe://example.org/ci" } });
    fireEvent.click(screen.getByRole("button", { name: "Connect Workload" }));

    expect(await screen.findByText(/exists, but nothing can use it yet/)).toBeInTheDocument();
    expect(accounts.setProjectRole).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole("button", { name: "Try Again" }));

    await waitFor(() =>
      expect(accounts.setProjectRole).toHaveBeenCalledWith("account-1", "viewer")
    );
    expect(accounts.create).toHaveBeenCalledTimes(1);
    expect(accounts.createRegistration).toHaveBeenCalledTimes(2);
  });
});
