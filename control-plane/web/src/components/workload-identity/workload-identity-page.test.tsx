import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { toast } from "sonner";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { WorkloadIdentity } from "@/types/api";
import { workloadRegistrationsApi } from "@/lib/api/platform-services";
import { ApiError } from "@/lib/api/client";
import { WorkloadIdentityPageContent } from "./workload-identity-page";

const state = vi.hoisted(() => ({
  isSystemAdmin: false,
  allowed: true,
  grantable: ["project-1"],
  unreadable: [] as string[],
  openPolicies: [] as string[],
  identities: [] as unknown[],
}));
const api = vi.hoisted(() => ({
  list: vi.fn(),
  issuer: vi.fn(),
  hosts: vi.fn(),
  overview: vi.fn(),
  setCertificate: vi.fn(),
}));
const policies = vi.hoisted(() => ({ list: vi.fn(), create: vi.fn() }));
const projects = vi.hoisted(() => [
  { id: "project-0", name: "app" },
  { id: "project-1", name: "web" },
]);
const accounts = vi.hoisted(() => ({
  create: vi.fn(),
  createRegistration: vi.fn(),
  listRegistrations: vi.fn(),
}));

vi.mock("@/providers", () => ({
  useAuth: () => ({ user: { isSystemAdmin: state.isSystemAdmin } }),
  useOrganization: () => ({ currentOrg: { id: "org-1", name: "Northwind" }, isLoading: false }),
}));
vi.mock("@/lib/hooks", async (original) => ({
  ...(await original<object>()),
  usePermissions: (checks: { key: string; action: string; node: { type: string; id: string } }[]) => ({
    permissions: Object.fromEntries(
      checks.map(({ key, action, node }) => [
        key,
        state.allowed &&
          (node.type !== "project" || state.grantable.includes(node.id)) &&
          !(action === "iam:readPolicy" && state.unreadable.includes(node.id)),
      ])
    ),
    isLoading: false,
    error: null,
    refetch: vi.fn(),
  }),
}));
vi.mock("@/lib/hooks/use-projects", async (original) => ({
  ...(await original<object>()),
  useProjectsForOrganization: () => ({ data: projects }),
}));
vi.mock("@/lib/api/access-policies", () => ({ accessPoliciesApi: policies }));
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
    policies: [],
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
    grantable: ["project-1"],
    unreadable: [],
    openPolicies: [],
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
        openPolicies: state.openPolicies,
      };
    }
  );
  policies.list.mockResolvedValue([]);
  api.issuer.mockResolvedValue({ available: false, guests: 0 });
});
afterEach(() => {
  cleanup();
  vi.resetAllMocks();
});

/** Returns a function that renders again, with what `state` holds by then. */
function renderPage(): () => void {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  const page = () => (
    <QueryClientProvider client={client}>
      <WorkloadIdentityPageContent />
    </QueryClientProvider>
  );
  const { rerender } = render(page());
  return () => rerender(page());
}

/** Fills in and submits the dialog that connects a workload. */
async function connect(spiffeId = "spiffe://example.org/ci"): Promise<HTMLElement> {
  fireEvent.click(await screen.findByRole("button", { name: "Connect a Workload" }));
  fireEvent.change(screen.getByLabelText("Name"), { target: { value: "nightly" } });
  fireEvent.change(screen.getByLabelText("SPIFFE ID"), {
    target: { value: spiffeId },
  });
  const submit = screen.getByRole("button", { name: "Connect Workload" });
  fireEvent.click(submit);
  return submit;
}

/** The policy that the dialog makes last. */
const nightlyViewer = {
  name: "nightly-viewer-web",
  effect: "allow",
  permissions: ["viewer"],
  who: [{ type: "service_account", id: "account-1" }],
  where: [{ type: "project", id: "project-1" }],
};

const details = () => within(screen.getByRole("complementary", { name: "Identity details" }));

describe("the Workload Identity page", () => {
  it("registers a standalone identity without creating a service account", async () => {
    state.isSystemAdmin = true;
    const create = vi.spyOn(workloadRegistrationsApi, "create").mockResolvedValue({
      kind: "workload", id:"worker", spiffeId:"spiffe://example.org/worker"
    });
    renderPage();
    fireEvent.click(await screen.findByRole("button", {name:"Register identity"}));
    const dialog=within(screen.getByRole("dialog"));
    fireEvent.change(dialog.getByLabelText("SPIFFE ID"),{target:{value:"spiffe://example.org/worker"}});
    fireEvent.click(dialog.getByRole("button",{name:"Register identity"}));
    await waitFor(()=>expect(create.mock.calls[0][0]).toMatchObject({organizationId:"org-1",spiffeId:"spiffe://example.org/worker"}));
    expect(accounts.create).not.toHaveBeenCalled();
  });

  it("lists what has access first and keeps idle guests to a count", async () => {
    renderPage();
    expect(await screen.findByRole("heading", { name: /Has access to Strato/ })).toBeVisible();
    expect(details().getByRole("heading", { name: "runner" })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /plain/ })).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "Show it" }));
    expect(await screen.findByRole("button", { name: /plain/ })).toBeInTheDocument();
  });

  it("says whether a guest has a certificate, and nothing for identities that aren't guests", async () => {
    state.identities = [
      ...state.identities,
      identity("deployer", { kind: "service_account", roles: [viewer] }),
    ];
    renderPage();
    expect(await screen.findByRole("button", { name: /^db-1.*Certificate\s*On$/ })).toBeVisible();
    expect(screen.getByRole("button", { name: /^runner.*Certificate\s*Off$/ })).toBeVisible();
    expect(screen.getByRole("button", { name: /^deployer/ })).not.toHaveAccessibleName(/Certificate|Off/);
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
      .mockRejectedValueOnce(new ApiError(409, "already registered"))
      .mockResolvedValue({});
    accounts.listRegistrations.mockResolvedValue([]);
    policies.create.mockResolvedValue({});
    renderPage();
    await connect();

    expect(await screen.findByText(/exists, but nothing can use it yet/)).toBeInTheDocument();
    expect(policies.create).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole("button", { name: "Try Again" }));

    await waitFor(() =>
      expect(policies.create).toHaveBeenCalledWith(nightlyViewer)
    );
    expect(accounts.create).toHaveBeenCalledTimes(1);
    expect(accounts.createRegistration).toHaveBeenCalledTimes(2);
  });

  it("doesn't take over an account that an unanswered request may have made", async () => {
    accounts.create
      .mockRejectedValueOnce(new TypeError("Failed to fetch"))
      .mockRejectedValueOnce(new ApiError(409, "already exists"));
    const error = vi.spyOn(toast, "error");
    renderPage();
    const submit = await connect();
    await waitFor(() => expect(error).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(submit).toBeEnabled());
    fireEvent.click(submit);

    await waitFor(() =>
      expect(error).toHaveBeenLastCalledWith(expect.stringContaining("maybe from your last try"))
    );
    expect(accounts.createRegistration).not.toHaveBeenCalled();
    expect(policies.create).not.toHaveBeenCalled();
  });

  it("goes on when an unanswered request already added the SPIFFE ID", async () => {
    accounts.create.mockResolvedValue({ id: "account-1", name: "nightly" });
    accounts.createRegistration
      .mockRejectedValueOnce(new ApiError(504, "Gateway timeout"))
      .mockRejectedValueOnce(new ApiError(409, "already registered"));
    accounts.listRegistrations.mockResolvedValue([{ spiffeId: "spiffe://example.org/ci" }]);
    policies.create.mockResolvedValue({});
    renderPage();
    await connect();
    const again = await screen.findByRole("button", { name: "Try Again" });
    await waitFor(() => expect(again).toBeEnabled());
    // Another one now could leave two on the account, and the policy is for both.
    expect(screen.getByLabelText("SPIFFE ID")).toBeDisabled();
    fireEvent.click(again);

    await waitFor(() =>
      expect(policies.create).toHaveBeenCalledWith(nightlyViewer)
    );
  });

  it("lets a SPIFFE ID be corrected once it is known not to be registered", async () => {
    accounts.create.mockResolvedValue({ id: "account-1", name: "nightly" });
    accounts.createRegistration
      .mockRejectedValueOnce(new ApiError(502, "Bad gateway"))
      .mockRejectedValueOnce(new ApiError(400, "Not a valid SPIFFE ID"));
    renderPage();
    await connect();
    const again = await screen.findByRole("button", { name: "Try Again" });
    await waitFor(() => expect(again).toBeEnabled());
    expect(screen.getByLabelText("SPIFFE ID")).toBeDisabled();
    fireEvent.click(again);
    await waitFor(() => expect(screen.getByLabelText("SPIFFE ID")).toBeEnabled());
    expect(policies.create).not.toHaveBeenCalled();
  });

  it("recognizes a registered trust domain by the form the registry keeps", async () => {
    accounts.create.mockResolvedValue({ id: "account-1", name: "nightly" });
    accounts.createRegistration
      .mockRejectedValueOnce(new ApiError(504, "Gateway timeout"))
      .mockRejectedValueOnce(new ApiError(409, "already registered"));
    accounts.listRegistrations.mockResolvedValue([{ spiffeId: "spiffe://example.org/" }]);
    policies.create.mockResolvedValue({});
    renderPage();
    await connect("spiffe://example.org");
    const again = await screen.findByRole("button", { name: "Try Again" });
    await waitFor(() => expect(again).toBeEnabled());
    fireEvent.click(again);
    await waitFor(() =>
      expect(policies.create).toHaveBeenCalledWith(nightlyViewer)
    );
  });

  it("doesn't make a second policy after an unanswered request, and takes the next free name", async () => {
    accounts.create.mockResolvedValue({ id: "account-1", name: "nightly" });
    accounts.createRegistration.mockResolvedValue({});
    policies.create
      .mockRejectedValueOnce(new ApiError(409, "already has a policy named nightly-viewer-web"))
      .mockRejectedValueOnce(new ApiError(504, "Gateway timeout"));
    renderPage();
    await connect();
    const again = await screen.findByRole("button", { name: "Try Again" });
    await waitFor(() => expect(again).toBeEnabled());
    expect(policies.create).toHaveBeenLastCalledWith({ ...nightlyViewer, name: "nightly-viewer-web-2" });
    // Otherwise the first choice could stay next to the second.
    expect(screen.getByLabelText("Access")).toBeDisabled();

    policies.list.mockResolvedValue([{ id: "p", who: nightlyViewer.who }]);
    fireEvent.click(again);
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
    expect(policies.create).toHaveBeenCalledTimes(2);
    expect(accounts.createRegistration).toHaveBeenCalledTimes(1);
  });

  it("asks for another project when the chosen one can't be given out any more", async () => {
    state.grantable = ["project-0", "project-1"];
    const again = renderPage();
    fireEvent.click(await screen.findByRole("button", { name: "Connect a Workload" }));
    expect(screen.getByRole("combobox", { name: "Project" })).toHaveValue("project-0");

    state.unreadable = ["project-0"];
    again();
    expect(screen.getByRole("combobox", { name: "Project" })).toHaveValue("");
    expect(screen.getByRole("button", { name: "Connect Workload" })).toBeDisabled();
    fireEvent.change(screen.getByRole("combobox", { name: "Project" }), { target: { value: "project-1" } });
    expect(screen.getByRole("button", { name: "Connect Workload" })).toBeEnabled();
  });

  it("shows the policies that name an identity, a VM by its own ID", async () => {
    policies.list.mockResolvedValue([
      {
        id: "p1", name: "runner-restarts", effect: "allow", permissions: ["vm:restart"], ended: false,
        where: [{ type: "project", id: "project-1", name: "web" }],
      },
    ]);
    state.identities = [identity("registration-1", { name: "runner", resourceId: "vm-1" })];
    renderPage();
    expect(await screen.findByRole("link", { name: "runner-restarts" })).toHaveAttribute(
      "href", "/access/policies/p1"
    );
    expect(policies.list).toHaveBeenCalledWith({ who: "virtual_machine/vm-1" }, expect.anything());
    expect(details().getByRole("link", { name: "Create Policy" })).toHaveAttribute(
      "href", "/access/policies/new?who=virtual_machine/vm-1"
    );
  });

  it("names access that comes from custom policies", async () => {
    state.openPolicies = ["anyone-reads"];
    state.identities = [identity("runner", { policies: [{ id: "p", name: "deploy-vms" }] })];
    renderPage();
    expect(await screen.findByRole("link", { name: "anyone-reads" })).toBeInTheDocument();
    expect(details().getByText("Custom policy deploy-vms")).toBeInTheDocument();
  });
});
