import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { ApiError } from "@/lib/api/client";
import { confirmAction } from "@/providers/confirmation-provider";
import type { AccessPolicy } from "@/types/api";
import NewPolicyPage from "@/app/(dashboard)/access/policies/new/page";
import { PlaceAccess, PolicyEditor, PolicyList } from ".";
import { itemKey } from "./policy-model";

const router = vi.hoisted(() => ({ push: vi.fn() }));
const search = vi.hoisted(() => ({ value: "" }));
const mayShare = vi.hoisted(() => ({ value: true }));
const api = vi.hoisted(() => ({
  list: vi.fn(), get: vi.fn(), create: vi.fn(), update: vi.fn(), delete: vi.fn(), preview: vi.fn(), lookUp: vi.fn(),
  detach: vi.fn(), usage: vi.fn(),
}));
const explain = vi.hoisted(() => vi.fn());
const refreshSession = vi.hoisted(() => vi.fn());
const billing = vi.hoisted(() => ({ type: "project" as const, id: "p-1", name: "billing" }));
const web = vi.hoisted(() => ({
  type: "virtual_machine" as const, id: "vm-1", name: "web-1", project: "billing",
}));

vi.mock("next/navigation", () => ({
  useRouter: () => router,
  useSearchParams: () => new URLSearchParams(search.value),
}));
vi.mock("@/lib/api/access-policies", () => ({ accessPoliciesApi: api }));
vi.mock("@/lib/api/authorization", () => ({ authorizationApi: { explain } }));
vi.mock("@/providers", () => ({
  useOrganization: () => ({ currentOrg: { id: "org" } }),
  useAuth: () => ({ refresh: refreshSession }),
}));
vi.mock("@/lib/hooks", async (original) => ({
  ...(await original<object>()),
  usePermissions: () => ({ permissions: { set_policy: mayShare.value } }),
  useActionCatalog: () => ({
    data: [
      {
        service: "vm",
        actions: ["vm:restart", "vm:create"].map((action) => ({
          action, service: "vm", resourceTypes: action === "vm:create" ? ["project"] : ["project", "virtual_machine"],
          roles: [], membershipDerived: false,
        })),
      },
    ],
  }),
}));
vi.mock("@/lib/hooks/use-label-keys", () => ({
  useLabelKeys: () => [],
  useOwnLabels: () => ({ isLoading: false, isError: false }),
}));
vi.mock("@/providers/confirmation-provider", () => ({ confirmAction: vi.fn() }));
vi.mock("@/components/layout/org-access-page", () => ({
  PageActions: ({ children }: { children: React.ReactNode }) => children,
}));
const namesFor = vi.hoisted(() => vi.fn());
vi.mock("./use-policy-options", () => ({
  useNameOptions: (organizationId: string) => (namesFor(organizationId), {
    principals: [{ key: "virtual_machine/vm-1", item: web, label: "web-1", group: "VMs" }],
    places: [{ key: "project/p-1", item: billing, label: "billing", group: "Projects" }],
    isLoading: false,
  }),
  useSystemAdminOptions: () => [
    { key: "user/u-1", item: { type: "user", id: "u-1", name: "ana" }, label: "Ana", group: "People" },
  ],
  usePermissionOptions: () => [
    { key: "vm:editor", label: "Editor on VMs", group: "Sets for one type" },
    { key: "vm:restart", label: "Restart: VMs", detail: "vm:restart", group: "Single permissions for VMs" },
  ],
}));

const policy = (over: Partial<AccessPolicy> = {}): AccessPolicy => ({
  id: "1", organizationId: "org", name: "billing-viewers", effect: "allow", permissions: ["viewer"],
  everyone: false, who: [web], except: [], where: [billing], hiddenPlaces: 0, ended: false, origin: "manual",
  canChange: true, canDetach: false, revision: 3, ...over,
});

function show(page: React.ReactNode) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  render(<QueryClientProvider client={client}>{page}</QueryClientProvider>);
}

const file = () => screen.getByRole<HTMLTextAreaElement>("textbox", { name: "Policy file" });
const type = (element: HTMLElement, value: string) => fireEvent.change(element, { target: { value } });
/** Types in a picker and takes the first thing it offers. */
function pick(name: string, text: string) {
  const field = screen.getByRole("combobox", { name });
  fireEvent.focus(field);
  type(field, text);
  fireEvent.keyDown(field, { key: "Enter" });
}

beforeEach(() => {
  search.value = "";
  mayShare.value = true;
  vi.mocked(confirmAction).mockResolvedValue(true);
  api.list.mockResolvedValue([]);
  api.usage.mockResolvedValue({ enoughHistory: false, actions: [], unused: [] });
  api.preview.mockResolvedValue({ actions: ["vm:restart"], people: 0, machines: 1, affected: [], hiddenAffected: 0 });
});
afterEach(() => {
  cleanup();
  vi.resetAllMocks();
});

describe("the policy editor", () => {
  it("keeps the form and the file the same, whichever is edited", async () => {
    show(<PolicyEditor organizationId="org" place={billing} />);
    expect(file().value).toContain("- project: billing");
    expect(screen.getByRole("button", { name: "Create Policy" })).toBeDisabled();

    type(screen.getByLabelText("Name"), "Web Restarts");
    pick("Add a permission", "restart");
    pick("Add who it is for", "web");
    expect(file().value).toContain("name: web-restarts\nallow:\n  - vm:restart\nwho:\n  - vm: billing/web-1");

    type(file(), file().value.replace("vm:restart", "vm:editor"));
    expect(screen.getByText("Editor on VMs")).toBeInTheDocument();
    expect(screen.queryByText("Restart: VMs")).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "Create Policy" }));
    await waitFor(() =>
      expect(api.create).toHaveBeenCalledWith({
        name: "web-restarts", effect: "allow", permissions: ["vm:editor"], everyone: false,
        who: [{ type: "virtual_machine", id: "vm-1" }], except: [], where: [{ type: "project", id: "p-1" }],
      })
    );
    expect(router.push).toHaveBeenCalledWith("/access/policies");
  });

  it("won't save while the file has a mistake, and a form edit replaces the file", () => {
    show(<PolicyEditor organizationId="org" policy={policy()} />);
    const saved = file().value;
    type(file(), saved.replace("allow:", "alow:"));
    expect(screen.getByText(/"alow" isn't a field/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Save Policy" })).toBeDisabled();

    type(screen.getByLabelText("Description"), "why");
    expect(file().value).toContain("description: why\nallow:");
    expect(screen.getByRole("button", { name: "Save Policy" })).toBeEnabled();
  });

  it("asks only for the person and the end when it adds a system admin", async () => {
    show(<PolicyEditor who={{ type: "user", id: "u-1", name: "Ana.Lima" }} />);
    expect(screen.getByLabelText("Name")).toHaveValue("ana-lima-system-admin");
    expect(screen.queryByRole("textbox", { name: "Policy file" })).not.toBeInTheDocument();
    expect(screen.queryByRole("combobox", { name: "Add a permission" })).not.toBeInTheDocument();
    expect(screen.queryByRole("combobox", { name: "Add where it applies" })).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "Create Policy" }));
    await waitFor(() =>
      expect(api.create).toHaveBeenCalledWith({
        name: "ana-lima-system-admin", effect: "allow", permissions: ["system-admin"], everyone: false,
        who: [{ type: "user", id: "u-1" }], except: [],
        where: [{ type: "platform", id: "00000000-0000-0000-0000-0000000000ff" }],
      })
    );
    expect(router.push).toHaveBeenCalledWith("/admin/users");
    // Who is system admin is in the session, also for the viewer.
    expect(refreshSession).toHaveBeenCalledOnce();
  });

  it("shows what signs in as a service account before it becomes system admin", async () => {
    api.preview.mockResolvedValue({
      actions: [], people: 0, machines: 1, affected: [], hiddenAffected: 0,
      signIns: [
        { id: "r-1", serviceAccountId: "sa-1", kind: "spiffe", identity: "spiffe://strato.local/ops/robot" },
        { id: "t-1", serviceAccountId: "sa-1", kind: "oidc", identity: "repo:acme@1/deploy@2", issuer: "https://ci.example.com" },
      ],
    });
    show(<PolicyEditor who={{ type: "service_account", id: "sa-1", name: "robot" }} />);
    expect(await screen.findByText("spiffe://strato.local/ops/robot")).toBeInTheDocument();
    expect(screen.getByText("repo:acme@1/deploy@2")).toHaveTextContent("from https://ci.example.com");
    // Not the name in the form, and none that another policy could have.
    expect(api.preview.mock.calls[0][0]).toMatchObject({ name: "sign-ins-of-sa-1" });

    // A save says what was shown, and a refusal loads it again.
    api.create.mockRejectedValueOnce(new Error("Something else signs in"));
    fireEvent.click(screen.getByRole("button", { name: "Create Policy" }));
    expect(await screen.findByText("Something else signs in")).toBeInTheDocument();
    expect(api.create.mock.calls[0][0]).toMatchObject({ confirmedSignIns: ["r-1", "t-1"] });
    await waitFor(() => expect(api.preview).toHaveBeenCalledTimes(2));
  });

  it("narrows a place by a label, and asks what a block does without it", async () => {
    show(<PolicyEditor organizationId="org" place={billing} />);
    type(screen.getByLabelText("Name"), "no-restarts");
    pick("Add a permission", "restart");
    pick("Add who it is for", "web");
    const addLabel = (key: string, value?: string) => {
      fireEvent.click(screen.getByRole("button", { name: "Only what has a label in billing" }));
      if (!value) type(screen.getByLabelText("Kind of label"), "same");
      type(screen.getByLabelText("Label key"), key);
      if (value) type(screen.getByLabelText("Label value"), value);
      fireEvent.click(screen.getByRole("button", { name: "Add Label" }));
    };
    addLabel("class", "restricted");
    expect(screen.getByText(/gives no permission to create something new/)).toBeInTheDocument();
    expect(screen.queryByLabelText("What lacks the label is")).not.toBeInTheDocument();
    addLabel("team");

    fireEvent.click(screen.getByLabelText("Block"));
    expect(file().value).toContain(
      "- project: billing\n    label: class=restricted\n    same-label: team\nunlabeled: block"
    );
    type(screen.getByLabelText("What lacks the label is"), "allow");
    fireEvent.click(screen.getByRole("button", { name: "Remove Same team" }));

    fireEvent.click(screen.getByRole("button", { name: "Create Policy" }));
    await waitFor(() => expect(api.create).toHaveBeenCalledOnce());
    expect(api.create.mock.calls[0][0]).toMatchObject({
      where: [{ type: "project", id: "p-1", labels: [{ key: "class", value: "restricted" }] }],
      unlabeled: "allow",
    });
  });

  it("tells a label key that reads like a rule on shared labels from that rule", () => {
    const key = (narrowing: object) => itemKey({ ...billing, ...narrowing });
    expect(key({ labels: [{ key: "same team" }] })).not.toBe(key({ sameLabels: ["team"] }));
    expect(key({ sameLabels: ["a", "b"] })).not.toBe(key({ sameLabels: ["a b"] }));
    expect(key({ sameLabels: ["a", "b"] })).toBe(key({ sameLabels: ["b", "a"] }));
  });

  it("takes everyone who carries a label, typed by its name", async () => {
    api.lookUp.mockResolvedValue({
      who: [{ type: "label", id: "made-from-it", name: "team=payments", key: "team", value: "payments" }], where: [],
    });
    show(<PolicyEditor organizationId="org" place={billing} />);
    pick("Add who it is for", "label/team=payments");
    await waitFor(() => expect(file().value).toContain("who:\n  - label: team=payments"));
    expect(api.lookUp).toHaveBeenCalledWith("org", { who: ["label/team=payments"], where: [] });
  });

  it("won't turn a saved allow into a block", () => {
    show(<PolicyEditor organizationId="org" policy={policy()} />);
    const saved = file().value;
    type(file(), saved.replace("allow:", "block:"));
    expect(screen.getByText(/An allow can't become a block/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Save Policy" })).toBeDisabled();
    type(file(), saved);
    expect(screen.getByRole("button", { name: "Save Policy" })).toBeEnabled();
  });

  it("asks the server for a name that the form doesn't know", async () => {
    api.lookUp.mockResolvedValueOnce({
      who: [{ type: "user", id: "u-1", name: "bob" }], where: [],
    });
    show(<PolicyEditor organizationId="org" policy={policy()} />);
    type(file(), file().value.replace("vm: billing/web-1", "user: bob@example.com"));
    expect(screen.getByRole("button", { name: "Save Policy" })).toBeDisabled();
    expect(await screen.findByRole("button", { name: "Remove bob" })).toBeInTheDocument();
    expect(api.lookUp).toHaveBeenCalledWith("org", { who: ["user/bob@example.com"], where: [] });

    api.lookUp.mockRejectedValueOnce(new ApiError(400, "You can see no user named 'eve'"));
    type(file(), file().value.replace("bob@example.com", "eve"));
    expect(await screen.findByText(/You can see no user named 'eve'/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Save Policy" })).toBeDisabled();
  });

  it("keeps what changed while a name was looked up", async () => {
    let answer: (found: object) => void = () => {};
    api.lookUp.mockReturnValue(new Promise((resolve) => (answer = resolve)));
    show(<PolicyEditor organizationId="org" policy={policy()} />);
    pick("Add who it is for", "user/mia");
    fireEvent.click(screen.getByRole("button", { name: "Remove web-1" }));
    // Saving now would leave the name out.
    type(screen.getByLabelText("Description"), "why");
    expect(screen.getByRole("button", { name: "Save Policy" })).toBeDisabled();
    answer({ who: [{ type: "user", id: "u-1", name: "mia" }], where: [] });
    await waitFor(() => expect(file().value).toContain("- user: mia"));
    expect(screen.getByRole("button", { name: "Save Policy" })).toBeEnabled();
    expect(file().value).not.toContain("web-1");
  });

  it("sends only what changed, with the revision it started from", async () => {
    show(<PolicyEditor organizationId="org" policy={policy({ until: "2027-02-01T00:00:00Z" })} />);
    api.update.mockRejectedValueOnce(new ApiError(409, "Someone changed this policy"));
    fireEvent.change(screen.getByLabelText("Description"), { target: { value: "why" } });
    fireEvent.click(screen.getByRole("button", { name: "Save Policy" }));
    // The refusal is shown, and the edits stay.
    expect(await screen.findByRole("alert")).toHaveTextContent("Someone changed this policy");
    expect(api.update).toHaveBeenCalledWith("1", { revision: 3, description: "why" });
    expect(screen.getByLabelText("Description")).toHaveValue("why");
    expect(router.push).not.toHaveBeenCalled();
  });

  it("says that a block for the same label keeps people out of what is theirs", async () => {
    const own = policy({
      effect: "block", everyone: true, who: [], where: [{ ...billing, sameLabels: ["team"] }], unlabeled: "allow",
    });
    show(<PolicyEditor organizationId="org" policy={own} />);
    expect(await screen.findByText(/"Same team" blocks people from what has their own team/)).toBeInTheDocument();
  });

  it("shows whom a block takes permissions from before it is saved", async () => {
    api.preview.mockResolvedValue({
      actions: ["vm:delete"], affected: [
        { id: "2", name: "billing-admins", actions: ["vm:delete"], conditional: false },
      ], hiddenAffected: 1,
    });
    show(<PolicyEditor organizationId="org" policy={policy({ effect: "block", everyone: true, who: [] })} />);
    expect(await screen.findByText("billing-admins")).toBeInTheDocument();
    expect(screen.getByText(/Blocks\s*everyone\s*from\s*1 permission/)).toBeInTheDocument();
    expect(screen.getByText(/1 more that you can't see/)).toBeInTheDocument();
  });

  it("says which labels saving locks, and lets the author leave them open", async () => {
    api.preview.mockResolvedValue({
      actions: ["vm:delete"], affected: [], hiddenAffected: 0, lockedLabelKeys: ["class", "team"],
    });
    show(<PolicyEditor organizationId="org" policy={policy({ effect: "block", everyone: true, who: [] })} />);
    const lock = await screen.findByRole("checkbox", { name: /Lock the labels/ });
    expect(lock).toBeChecked();
    expect(screen.getByText("class, team")).toBeInTheDocument();

    // Whoever may not lock them can still save the policy.
    api.preview.mockResolvedValue({ actions: ["vm:delete"], affected: [], hiddenAffected: 0, lockedLabelKeys: [] });
    fireEvent.click(lock);
    await waitFor(() =>
      expect(api.preview).toHaveBeenLastCalledWith(expect.objectContaining({ lockLabelKeys: [] }), expect.anything())
    );
    expect(screen.getByRole("checkbox", { name: /Lock the labels/ })).not.toBeChecked();
    api.update.mockResolvedValue(policy());
    type(screen.getByLabelText("Description"), "why");
    fireEvent.click(screen.getByRole("button", { name: "Save Policy" }));
    await waitFor(() =>
      expect(api.update).toHaveBeenCalledWith("1", { revision: 3, description: "why", lockLabelKeys: [] })
    );
  });

  it("offers to leave the labels open when the author may not lock them", async () => {
    api.preview.mockRejectedValue(new ApiError(403, "locking them takes 'label:manage'"));
    show(
      <PolicyEditor
        organizationId="org"
        policy={policy({ effect: "block", everyone: true, who: [], when: 'resource.hasTag("class")' })}
      />
    );
    expect(await screen.findByText(/takes 'label:manage'/)).toBeInTheDocument();
    expect(screen.getByRole("checkbox", { name: /Lock the labels/ })).toBeChecked();
  });

  it("is read-only for a policy that comes from files, and says so", async () => {
    show(
      <PolicyEditor
        organizationId="org"
        policy={policy({ canChange: false, canDetach: true, origin: "files", originRef: "infra/policies" })}
      />
    );
    expect(screen.getByText(/From files in infra\/policies/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Save Policy" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Delete" })).not.toBeInTheDocument();
    expect(file()).toHaveAttribute("readonly");
    expect(screen.getByLabelText("Name")).toBeDisabled();

    fireEvent.click(screen.getByRole("button", { name: "Stop Managing from Files" }));
    await waitFor(() => expect(api.detach).toHaveBeenCalledWith("1"));
    expect(confirmAction).toHaveBeenCalled();
  });
});

describe("the use of a policy", () => {
  const usage = {
    enoughHistory: true, unused: ["vm:restart", "vm:create"], withoutUnused: ["vm:read"],
    actions: [{ action: "vm:read", lastUsed: "2026-12-01" }, { action: "vm:restart" }, { action: "vm:create" }],
  };

  it("puts the permissions that were used in the form, and saves nothing by itself", async () => {
    api.usage.mockResolvedValue(usage);
    show(<PolicyEditor organizationId="org" policy={policy({ permissions: ["vm:editor"], lastUsed: "2026-12-01" })} />);
    expect(await screen.findByText(/2 of 3 permissions weren't used/)).toBeInTheDocument();
    expect(screen.getByText("Last used: Dec 1, 2026")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "Take Out the Unused" }));
    expect(file().value).toContain("allow:\n  - vm:read\nwho:");
    expect(api.update).not.toHaveBeenCalled();
  });

  it("doesn't suggest what was right for an older revision", async () => {
    api.usage.mockResolvedValue(usage);
    const client = new QueryClient({ defaultOptions: { queries: { retry: false, staleTime: 60_000 } } });
    const open = (revision: number) =>
      render(
        <QueryClientProvider client={client}>
          <PolicyEditor organizationId="org" policy={policy({ permissions: ["vm:editor"], revision })} />
        </QueryClientProvider>
      );
    open(3);
    expect(await screen.findByRole("button", { name: "Take Out the Unused" })).toBeInTheDocument();
    cleanup();
    api.usage.mockResolvedValue({ ...usage, enoughHistory: false, unused: [], withoutUnused: undefined });
    open(4);
    expect(await screen.findByText(/Permissions are compared 90 days after/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Take Out the Unused" })).not.toBeInTheDocument();
  });

  it("says what to change in the file of a policy that comes from files", async () => {
    api.usage.mockResolvedValue(usage);
    show(<PolicyEditor organizationId="org" policy={policy({ canChange: false, origin: "files", originRef: "infra" })} />);
    expect(await screen.findByText(/in the policy's file to this list/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Take Out the Unused" })).not.toBeInTheDocument();
  });
});

describe("the list of policies", () => {
  const block = policy({ id: "2", name: "no-deletes", effect: "block", permissions: ["vm:delete"], everyone: true, who: [] });
  const ended = policy({ id: "3", name: "last-week", ended: true, until: "2026-12-01T00:00:00Z" });

  it("hides ended policies, and filters by effect", async () => {
    api.list.mockResolvedValue([policy(), block, ended]);
    show(<PolicyList organizationId="org" />);
    expect(await screen.findByRole("link", { name: "billing-viewers" })).toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "last-week" })).not.toBeInTheDocument();

    type(screen.getByRole("combobox", { name: "Effect" }), "block");
    expect(screen.queryByRole("link", { name: "billing-viewers" })).not.toBeInTheDocument();
    expect(screen.getByRole("link", { name: "no-deletes" })).toBeInTheDocument();

    type(screen.getByRole("combobox", { name: "Effect" }), "");
    type(screen.getByRole("combobox", { name: "Show" }), "ended");
    expect(screen.getAllByRole("link", { name: /last-week|billing-viewers|no-deletes/ })).toHaveLength(1);
  });

  it("finds the ones that nobody used in 90 days, and only with that much history", async () => {
    const ago = (days: number) => new Date(Date.now() - days * 86_400_000).toISOString();
    api.list.mockResolvedValue([
      policy({ id: "4", name: "new", usageSince: ago(5) }),
      policy({ id: "5", name: "never", usageSince: ago(100) }),
      policy({ id: "6", name: "long-ago", usageSince: ago(200), lastUsed: ago(95).slice(0, 10) }),
      policy({ id: "7", name: "busy", usageSince: ago(200), lastUsed: ago(1).slice(0, 10) }),
      policy({ id: "8", name: "just-in-time", usageSince: ago(200), lastUsed: ago(90).slice(0, 10) }),
    ]);
    show(<PolicyList organizationId="org" />);
    expect(await screen.findByText("Not yet")).toBeInTheDocument();
    expect(screen.getByText(/^Not since/)).toBeInTheDocument();
    type(screen.getByRole("combobox", { name: "Show" }), "unused");
    const names = screen.getAllByRole("link", { name: /^(new|never|long-ago|busy|just-in-time)$/ });
    expect(names.map((link) => link.textContent)).toEqual(["never", "long-ago"]);
  });

  it("deletes only what the viewer may change, after asking", async () => {
    api.list.mockResolvedValue([policy(), { ...block, canChange: false }]);
    show(<PolicyList organizationId="org" />);
    fireEvent.click(await screen.findByRole("button", { name: "Delete billing-viewers" }));
    await waitFor(() => expect(api.delete.mock.calls[0][0]).toBe("1"));
    expect(confirmAction).toHaveBeenCalledOnce();
    expect(screen.queryByRole("button", { name: "Delete no-deletes" })).not.toBeInTheDocument();
    expect(screen.getByRole("button", { name: "View no-deletes" })).toBeInTheDocument();
  });

  it("narrows to one person, and carries them into a new policy", async () => {
    search.value = "who=user/u-1";
    api.list.mockResolvedValue([policy({ who: [{ type: "user", id: "u-1", name: "bob" }] })]);
    show(<PolicyList organizationId="org" />);
    expect(await screen.findByText("bob", { selector: "strong" })).toBeInTheDocument();
    expect(api.list).toHaveBeenCalledWith({ who: "user/u-1" }, expect.anything());
    expect(screen.getByRole("link", { name: "Create Policy" })).toHaveAttribute(
      "href", "/access/policies/new?who=user/u-1"
    );
  });
});

describe("the access of a place", () => {
  it("shows what reaches it, with blocks apart and ended policies left out", async () => {
    api.list.mockResolvedValue([
      policy(),
      policy({ id: "2", name: "no-deletes", effect: "block" }),
      policy({ id: "3", name: "last-week", ended: true }),
    ]);
    show(<PlaceAccess type="virtual_machine" id="vm-1" />);
    const link = await screen.findByRole("link", { name: "no-deletes" });
    const blocked = link.closest<HTMLElement>("[data-slot=card]")!;
    expect(within(blocked).getByText("What is blocked here")).toBeInTheDocument();
    expect(within(blocked).queryByRole("link", { name: "billing-viewers" })).not.toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "last-week" })).not.toBeInTheDocument();
    expect(screen.getByRole("link", { name: "Create Policy" })).toHaveAttribute(
      "href", "/access/policies/new?where=virtual_machine/vm-1"
    );
  });

  it("offers no new policy to someone who can't add one, and says who may look", async () => {
    mayShare.value = false;
    api.list.mockRejectedValue(new ApiError(403, "Forbidden"));
    show(<PlaceAccess type="virtual_machine" id="vm-1" />);
    expect(await screen.findByText(/You may not see who can reach this VM/)).toBeInTheDocument();
    expect(screen.queryByRole("link", { name: "Create Policy" })).not.toBeInTheDocument();
  });

  it("answers whether somebody may do something here, and names the policy that stops them", async () => {
    api.list.mockResolvedValue([]);
    explain.mockResolvedValue({
      allowed: false,
      explanation: {
        permission: "vm:restart", cause: "blocked", policies: [{ id: "2", name: "freeze" }],
      },
    });
    show(<PlaceAccess type="virtual_machine" id="vm-1" />);
    fireEvent.click(await screen.findByRole("button", { name: "Check Access" }));
    pick("Whose access to check", "web");
    const permission = screen.getByRole("combobox", { name: "Permission to check" });
    fireEvent.focus(permission);
    // Creating is a permission of the project, not of one VM.
    expect(screen.queryByRole("option", { name: /vm:create/ })).not.toBeInTheDocument();
    pick("Permission to check", "vm:restart");

    expect(await screen.findByText("No, not allowed")).toBeInTheDocument();
    expect(screen.getByText(/This blocks it/)).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "freeze" })).toHaveAttribute("href", "/access/policies/2");
    expect(explain).toHaveBeenCalledWith(
      { key: "answer", action: "vm:restart", node: { type: "virtual_machine", id: "vm-1" } },
      { type: "virtual_machine", id: "vm-1" },
      expect.anything()
    );
  });

  it("offers the people of the organization that is shown, not of the current one", async () => {
    api.list.mockResolvedValue([]);
    show(<PlaceAccess type="organization" id="other-org" />);
    fireEvent.click(await screen.findByRole("button", { name: "Check Access" }));
    expect(namesFor).toHaveBeenLastCalledWith("other-org");
    cleanup();

    search.value = "where=organization/other-org";
    show(<NewPolicyPage />);
    expect(await screen.findByRole("button", { name: "Create Policy" })).toBeInTheDocument();
    expect(namesFor).toHaveBeenLastCalledWith("other-org");
  });
});
