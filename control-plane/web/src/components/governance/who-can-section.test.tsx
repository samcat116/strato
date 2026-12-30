import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { WhoCanSection } from "./who-can-section";

const ORG = "aaaaaaaa-0000-0000-0000-000000000001";
const FOLDER = "aaaaaaaa-0000-0000-0000-000000000002";
const PROJECT = "aaaaaaaa-0000-0000-0000-000000000003";
const USER = "aaaaaaaa-0000-0000-0000-000000000004";
const GROUP = "aaaaaaaa-0000-0000-0000-000000000005";
const ROLE = "aaaaaaaa-0000-0000-0000-000000000006";
const STRANGER = "aaaaaaaa-0000-0000-0000-000000000007";
const GUARDRAIL = "aaaaaaaa-0000-0000-0000-000000000008";
const ACCOUNT = "aaaaaaaa-0000-0000-0000-000000000009";
const WORKLOAD = "aaaaaaaa-0000-0000-0000-00000000000a";

const organization = {
  id: ORG,
  name: "Acme",
  projects: [],
  organizationalUnits: [
    {
      id: FOLDER,
      name: "Platform",
      childOUs: [],
      projects: [{ id: PROJECT, name: "Edge" }],
    },
  ],
};

const { whoCan, catalog } = vi.hoisted(() => ({
  whoCan: vi.fn(),
  catalog: { data: undefined as unknown, isError: false },
}));

vi.mock("@/lib/api/platform-services", async (importOriginal) => ({
  ...(await importOriginal<object>()),
  platformOperationsApi: { whoCan },
}));
vi.mock("@/lib/hooks/use-project-integrations", () => ({
  useServiceAccounts: () => ({ data: [{ id: ACCOUNT, name: "deploy-bot" }] }),
}));
vi.mock("@/lib/hooks/use-workload-registrations", () => ({
  useWorkloadRegistrations: () => ({
    data: [{ id: WORKLOAD, spiffeId: "spiffe://acme.test/billing" }],
  }),
}));
vi.mock("@/lib/hooks", () => ({
  useActionCatalog: () => catalog,
  usePeople: () => ({
    data: [
      { id: USER, displayName: "Ada", username: "ada", email: "ada@acme.test" },
    ],
  }),
  useGroups: () => ({ data: [{ id: GROUP, name: "Operators" }] }),
  useHierarchy: () => ({ data: { organization } }),
  useBindableRoles: () => ({ data: [{ id: ROLE, name: "Editor" }] }),
}));
vi.mock("@/providers", () => ({
  useAuth: () => ({ user: { isSystemAdmin: true } }),
  useOrganization: () => ({ currentOrg: { id: ORG, name: "Acme" } }),
  useProjectContext: () => ({ currentProject: { id: PROJECT, name: "Edge" } }),
}));

function renderSection() {
  render(
    <QueryClientProvider
      client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}
    >
      <WhoCanSection />
    </QueryClientProvider>
  );
}

const answer = {
  action: "vm:read",
  node: { type: "project", id: PROJECT },
  ancestors: [],
  openToAllAuthenticatedUsers: false,
  authoredPolicies: [],
  authoredPolicyCaveat: false,
  ceilings: [
    {
      kind: "guardrail",
      id: GUARDRAIL,
      name: "no-reads",
      node: { type: "organization", id: ORG },
    },
  ],
  principals: [
    {
      // The control plane writes ids in upper case.
      principal: { type: "user", id: USER.toUpperCase() },
      source: "binding",
      role: ROLE.toUpperCase(),
      grantedOn: { type: "organizational_unit", id: FOLDER.toUpperCase() },
      via: { type: "group", id: GROUP.toUpperCase() },
      principalDisabled: false,
      principalExternalToOrg: false,
      ceilinged: true,
      ceilingPolicyIDs: [`guardrail-${GUARDRAIL}`],
    },
    {
      principal: { type: "user", id: STRANGER },
      source: "systemAdmin",
      principalDisabled: true,
      principalExternalToOrg: true,
    },
  ],
};

beforeEach(() => {
  catalog.data = [{ service: "vm", actions: [{ action: "vm:read" }] }];
  catalog.isError = false;
  whoCan.mockResolvedValue(answer);
});

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("WhoCanSection", () => {
  it("looks a project up by name and answers with names instead of ids", async () => {
    renderSection();
    await screen.findByRole("option", { name: "Platform / Edge" });
    fireEvent.change(screen.getByLabelText("Project"), {
      target: { value: PROJECT },
    });
    fireEvent.click(screen.getByRole("button", { name: "Look Up" }));

    const ada = (await screen.findByText("Ada")).closest("tr")!;
    expect(whoCan).toHaveBeenCalledWith({
      action: "vm:read",
      node: { type: "project", id: PROJECT },
    });
    expect(within(ada).getByText("Editor role")).toBeTruthy();
    expect(within(ada).getByText("Through group Operators")).toBeTruthy();
    expect(within(ada).getByText("Folder Platform")).toBeTruthy();
    expect(within(ada).getByText("Blocked by no-reads")).toBeTruthy();
    expect(within(ada).queryByText("Has access")).toBeNull();
  });

  it("shows the id of someone who isn't in the lists, and why they can't act", async () => {
    renderSection();
    await screen.findByRole("option", { name: "Platform / Edge" });
    fireEvent.change(screen.getByLabelText("Project"), {
      target: { value: PROJECT },
    });
    fireEvent.click(screen.getByRole("button", { name: "Look Up" }));

    const row = (await screen.findByText(STRANGER)).closest("tr")!;
    expect(within(row).getByText("System administrator")).toBeTruthy();
    expect(within(row).getByText("Account disabled")).toBeTruthy();
    expect(within(row).getByText("Outside the organization")).toBeTruthy();
  });

  it("tells machine identities from people, and claims nothing for a group", async () => {
    const grant = {
      source: "binding",
      role: ROLE,
      grantedOn: { type: "project", id: PROJECT },
      principalDisabled: false,
      principalExternalToOrg: false,
    };
    whoCan.mockResolvedValue({
      ...answer,
      principals: [
        { ...grant, principal: { type: "service_account", id: ACCOUNT } },
        { ...grant, principal: { type: "workload", id: WORKLOAD } },
        { ...grant, principal: { type: "group", id: GROUP } },
      ],
    });
    renderSection();
    fireEvent.change(screen.getByLabelText("Project"), {
      target: { value: PROJECT },
    });
    fireEvent.click(screen.getByRole("button", { name: "Look Up" }));

    const account = (await screen.findByText("deploy-bot")).closest("tr")!;
    expect(within(account).getByText("Service account")).toBeTruthy();
    const workload = screen
      .getByText("spiffe://acme.test/billing")
      .closest("tr")!;
    expect(within(workload).getByText("Workload")).toBeTruthy();
    // The server doesn't check groups against the ceilings.
    const group = screen.getByText("Operators").closest("tr")!;
    expect(within(group).queryByText("Has access")).toBeNull();
    expect(within(group).getByText("Grant to members")).toBeTruthy();
  });

  it.each([
    ["dns_record", "DNS record ID"],
    ["vm_snapshot", "VM checkpoint ID"],
  ])("still takes the id of a %s, which can't be listed", async (type, label) => {
    renderSection();
    fireEvent.change(screen.getByLabelText("Resource type"), {
      target: { value: type },
    });
    fireEvent.change(screen.getByLabelText(label), {
      target: { value: ` ${STRANGER} ` },
    });
    fireEvent.click(screen.getByRole("button", { name: "Look Up" }));

    await screen.findByText("Ada");
    expect(whoCan).toHaveBeenCalledWith({
      action: "vm:read",
      node: { type, id: STRANGER },
    });
  });

  it("lets the action be typed when the catalog can't be read", () => {
    catalog.data = undefined;
    catalog.isError = true;
    renderSection();
    expect(screen.getByLabelText("Action").tagName).toBe("INPUT");
  });
});
