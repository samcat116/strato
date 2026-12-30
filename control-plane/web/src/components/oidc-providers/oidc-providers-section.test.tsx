import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { OIDCProvider } from "@/types/api";
import { OIDCProvidersSection } from "./oidc-providers-section";

const plain = {
  id: "p-1",
  name: "Plain",
  clientID: "client",
  scopes: ["openid"],
  enabled: true,
  useNonce: true,
} as OIDCProvider;
const mapped = {
  ...plain,
  id: "p-2",
  name: "Mapped",
  groupMappings: [{ claimValue: "platform", groupID: "g-1" }],
} as OIDCProvider;

const permissions = vi.hoisted(() => ({ set_policy: true }));
const listed = vi.hoisted(() => ({ providers: [] as OIDCProvider[] }));
vi.mock("@/lib/hooks/use-permissions", () => ({
  usePermissions: () => ({ permissions }),
}));
vi.mock("@/lib/hooks/use-oidc-providers", () => {
  const mutation = () => ({ mutateAsync: vi.fn(), isPending: false });
  return {
    useOIDCProviders: () => ({ data: listed.providers, isLoading: false }),
    useCreateOIDCProvider: mutation,
    useUpdateOIDCProvider: mutation,
    useDeleteOIDCProvider: mutation,
    useTestOIDCProvider: mutation,
    oidcProviderErrorMessage: (error: Error) => error.message,
  };
});
vi.mock("@/lib/hooks/use-iam", () => ({
  useBindableRoles: () => ({ data: [], isError: false }),
}));
vi.mock("@/lib/hooks/use-groups", () => ({
  useGroups: () => ({ data: [], isError: false }),
}));

const disabled = (name: string) =>
  (screen.getByRole("button", { name }) as HTMLButtonElement).disabled;

describe("OIDCProvidersSection", () => {
  beforeEach(() => {
    listed.providers = [plain, mapped];
  });
  afterEach(cleanup);

  it("locks a provider that gives access for people who can't manage access", () => {
    permissions.set_policy = false;
    render(<OIDCProvidersSection orgId="org" canManage />);

    expect(disabled("Edit Mapped")).toBe(true);
    expect(disabled("Disable Mapped")).toBe(true);
    expect(disabled("Edit Plain")).toBe(false);
    expect(disabled("Disable Plain")).toBe(false);

    fireEvent.click(screen.getByRole("button", { name: "Edit Plain" }));
    fireEvent.mouseDown(screen.getByRole("tab", { name: /access/i }));
    expect(screen.getByText(/needs permission to manage access/)).toBeTruthy();
  });

  it("offers every change to people who can manage access", () => {
    permissions.set_policy = true;
    render(<OIDCProvidersSection orgId="org" canManage />);

    expect(disabled("Edit Mapped")).toBe(false);
    expect(disabled("Disable Mapped")).toBe(false);
  });

  it("shows a sign-in link with the organization's exact name", () => {
    render(<OIDCProvidersSection orgId="org" orgName="R&D Lab" canManage={false} />);

    expect(
      screen.getByText(`${window.location.origin}/login?org=R%26D+Lab`)
    ).toBeTruthy();
    expect(screen.getByRole("button", { name: "Copy sign-in link" })).toBeTruthy();
  });

  it("shows no sign-in link while every provider is disabled", () => {
    listed.providers = [{ ...plain, enabled: false }];
    render(<OIDCProvidersSection orgId="org" orgName="R&D Lab" canManage />);

    expect(screen.queryByText("Sign-in link")).toBeNull();
  });
});
