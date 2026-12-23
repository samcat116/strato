import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { OIDCProvider } from "@/types/api";
import { toast } from "sonner";
import { OIDCProviderDialog } from "./oidc-provider-dialog";

const { create, update } = vi.hoisted(() => ({
  create: vi.fn(),
  update: vi.fn(),
}));

vi.mock("@/lib/hooks/use-oidc-providers", () => ({
  useCreateOIDCProvider: () => ({ mutateAsync: create, isPending: false }),
  useUpdateOIDCProvider: () => ({ mutateAsync: update, isPending: false }),
  oidcProviderErrorMessage: (error: Error) => error.message,
}));
vi.mock("@/lib/hooks/use-iam", () => ({
  useBindableRoles: () => ({
    data: [
      { id: "r-viewer", name: "viewer" },
      { id: "r-editor", name: "editor" },
    ],
    isError: false,
  }),
}));
vi.mock("@/lib/hooks/use-groups", () => ({
  useGroups: () => ({ data: [{ id: "g-1", name: "Platform" }], isError: false }),
}));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));

const discoveryURL = "https://idp.example.test/.well-known/openid-configuration";
const provider = {
  id: "p-1",
  name: "Okta",
  clientID: "client",
  discoveryURL,
  authorizationEndpoint: "https://idp.example.test/authorize",
  tokenEndpoint: "https://idp.example.test/token",
  userinfoEndpoint: "https://idp.example.test/userinfo",
  jwksURI: "https://idp.example.test/jwks",
  scopes: ["openid", "email"],
  enabled: true,
  useNonce: true,
} as OIDCProvider;

const mapped = {
  ...provider,
  groupsClaim: "groups",
  adminClaimValues: ["admins"],
  defaultRoleID: "r-viewer",
  roleMappings: [{ claimValue: "devs", roleID: "r-editor" }],
  groupMappings: [{ claimValue: "platform", groupID: "g-1" }],
} as OIDCProvider;

function openAccess(value: OIDCProvider) {
  update.mockResolvedValue(undefined);
  render(
    <OIDCProviderDialog
      orgId="o-1"
      open
      onOpenChange={vi.fn()}
      provider={value}
    />
  );
  fireEvent.mouseDown(screen.getByRole("tab", { name: "Access" }));
}

async function saveAccess(edit: () => void) {
  openAccess(mapped);
  edit();
  fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));
  await waitFor(() => expect(update).toHaveBeenCalled());
  return update.mock.calls[0][0].data;
}

async function save(label: string, value: string) {
  update.mockResolvedValue(undefined);
  const onOpenChange = vi.fn();
  render(
    <OIDCProviderDialog
      orgId="o-1"
      open
      onOpenChange={onOpenChange}
      provider={provider}
    />
  );
  fireEvent.change(screen.getByLabelText(label), { target: { value } });
  fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));
  await waitFor(() => expect(onOpenChange).toHaveBeenCalledWith(false));
  return update.mock.calls[0][0];
}

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("OIDCProviderDialog", () => {
  it("sends the changed field, and the discovery URL so it is read again", async () => {
    expect(await save("Display Name", "Okta SSO")).toEqual({
      providerId: "p-1",
      data: { name: "Okta SSO", discoveryURL },
    });
  });

  it("clears an endpoint that was emptied", async () => {
    expect(await save("Userinfo Endpoint (optional)", "")).toEqual({
      providerId: "p-1",
      data: { userinfoEndpoint: "", discoveryURL },
    });
  });

  it("leaves the scopes alone when they are blanked", async () => {
    expect(await save("Scopes (separated by spaces)", " ")).toEqual({
      providerId: "p-1",
      data: { discoveryURL },
    });
  });

  it("sends only the mapping that changed", async () => {
    const data = await saveAccess(() => {
      fireEvent.change(screen.getByLabelText("Role mapping 1 role"), {
        target: { value: "r-viewer" },
      });
    });
    expect(data).toEqual({
      discoveryURL,
      roleMappings: [{ claimValue: "devs", roleID: "r-viewer" }],
    });
  });

  it("clears the claim, the default role and every mapping", async () => {
    const data = await saveAccess(() => {
      fireEvent.change(screen.getByLabelText("Groups Claim"), {
        target: { value: "" },
      });
      fireEvent.change(screen.getByLabelText("Administrator Claim Values"), {
        target: { value: "" },
      });
      fireEvent.change(screen.getByLabelText("Default Role"), {
        target: { value: "" },
      });
      fireEvent.click(
        screen.getByRole("button", { name: "Remove role mapping 1" })
      );
      fireEvent.click(
        screen.getByRole("button", { name: "Remove group mapping 1" })
      );
    });
    expect(data).toEqual({
      discoveryURL,
      groupsClaim: "",
      adminClaimValues: [],
      defaultRoleID: null,
      roleMappings: [],
      groupMappings: [],
    });
  });

  it("still shows a mapped group that no longer exists", () => {
    openAccess({
      ...mapped,
      groupMappings: [{ claimValue: "old", groupID: "g-gone" }],
    });
    const group = screen.getByLabelText<HTMLSelectElement>("Group mapping 1 group");
    expect(group.value).toBe("g-gone");
    expect(group.selectedOptions[0].text).toBe("Unknown group (g-gone)");
  });

  it("refuses a half-filled mapping and drops a blank one", async () => {
    openAccess(mapped);
    fireEvent.click(screen.getByRole("button", { name: "Add Group Mapping" }));
    fireEvent.change(screen.getByLabelText("Group mapping 2 claim value"), {
      target: { value: "ops" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));
    expect(toast.error).toHaveBeenCalledWith(
      "Each group mapping needs a claim value and a group"
    );
    expect(update).not.toHaveBeenCalled();

    fireEvent.change(screen.getByLabelText("Group mapping 2 claim value"), {
      target: { value: "" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));
    await waitFor(() => expect(update).toHaveBeenCalled());
    expect(update.mock.calls[0][0].data).toEqual({ discoveryURL });
  });

  it("keeps spaces around a claim value, which the server compares exactly", async () => {
    openAccess({
      ...mapped,
      adminClaimValues: ["Admins "],
      roleMappings: [{ claimValue: "Engineering ", roleID: "r-editor" }],
    });
    fireEvent.click(screen.getByRole("button", { name: "Add Role Mapping" }));
    fireEvent.change(screen.getByLabelText("Role mapping 2 claim value"), {
      target: { value: "support" },
    });
    fireEvent.change(screen.getByLabelText("Role mapping 2 role"), {
      target: { value: "r-viewer" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));
    await waitFor(() => expect(update).toHaveBeenCalled());
    expect(update.mock.calls[0][0].data).toEqual({
      discoveryURL,
      roleMappings: [
        { claimValue: "Engineering ", roleID: "r-editor" },
        { claimValue: "support", roleID: "r-viewer" },
      ],
    });
  });

  it("creates a provider with its mappings", async () => {
    create.mockResolvedValue(undefined);
    render(<OIDCProviderDialog orgId="o-1" open onOpenChange={vi.fn()} />);
    const fill = (label: string, value: string) =>
      fireEvent.change(screen.getByLabelText(label), { target: { value } });
    fill("Display Name", "Okta");
    fill("Client ID", "client");
    fill("Client Secret", "secret");
    fill("Discovery URL", discoveryURL);
    fireEvent.mouseDown(screen.getByRole("tab", { name: "Access" }));
    fill("Groups Claim", "groups");
    fill("Administrator Claim Values", "admins\nCN=Ops, DC=example\n");
    fill("Default Role", "r-viewer");
    fireEvent.click(screen.getByRole("button", { name: "Add Group Mapping" }));
    fill("Group mapping 1 claim value", "platform");
    fill("Group mapping 1 group", "g-1");
    fireEvent.click(screen.getByRole("button", { name: "Create Provider" }));
    await waitFor(() => expect(create).toHaveBeenCalled());
    expect(create.mock.calls[0][0]).toMatchObject({
      groupsClaim: "groups",
      adminClaimValues: ["admins", "CN=Ops, DC=example"],
      defaultRoleID: "r-viewer",
      roleMappings: [],
      groupMappings: [{ claimValue: "platform", groupID: "g-1" }],
    });
  });
});
