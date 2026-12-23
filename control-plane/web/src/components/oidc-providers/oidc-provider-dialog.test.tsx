import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { OIDCProvider } from "@/types/api";
import { OIDCProviderDialog } from "./oidc-provider-dialog";

const { update } = vi.hoisted(() => ({ update: vi.fn() }));

vi.mock("@/lib/hooks/use-oidc-providers", () => ({
  useCreateOIDCProvider: () => ({ mutateAsync: vi.fn(), isPending: false }),
  useUpdateOIDCProvider: () => ({ mutateAsync: update, isPending: false }),
  oidcProviderErrorMessage: (error: Error) => error.message,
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
});
