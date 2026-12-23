import { cleanup, render, screen } from "@testing-library/react";
import type { ReactNode } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";

import type { ActionCheckItem } from "@/types/api";
import WebhooksPage from "./page";

const mocks = vi.hoisted(() => ({
  allowed: new Set<string>(),
  error: null as Error | null,
}));

vi.mock("@/components/layout/org-access-page", () => ({
  // The organization admin check says no: webhooks must not depend on it.
  OrgAccessPage: ({
    children,
  }: {
    children: (access: { orgId: string; canManage: boolean }) => ReactNode;
  }) => children({ orgId: "org", canManage: false }),
}));
vi.mock("@/components/webhooks", () => ({
  WebhooksSection: ({ canManage }: { canManage: boolean }) => (
    <div>{canManage ? "manageable webhooks" : "read-only webhooks"}</div>
  ),
}));
vi.mock("@/lib/hooks", () => ({
  usePermissions: (checks: ActionCheckItem[]) => ({
    permissions: Object.fromEntries(
      checks.map((check) => [check.key, mocks.allowed.has(`${check.action}@${check.node.id}`)])
    ),
    isLoading: false,
    error: mocks.error,
    refetch: vi.fn(),
  }),
}));

const renderAs = (...allowed: string[]) => {
  mocks.allowed = new Set(allowed);
  render(<WebhooksPage />);
};

describe("WebhooksPage", () => {
  afterEach(() => {
    cleanup();
    mocks.error = null;
  });

  it("does not request webhooks for a member who cannot read them", () => {
    renderAs();

    expect(screen.getByText(/need the organization admin role/)).toBeInTheDocument();
    expect(screen.queryByText(/webhooks$/)).not.toBeInTheDocument();
  });

  it("shows webhooks without controls to someone who can only read them", () => {
    renderAs("webhook:read@org");
    expect(screen.getByText("read-only webhooks")).toBeInTheDocument();
  });

  it("offers the controls on webhook:manage", () => {
    renderAs("webhook:read@org", "webhook:manage@org");
    expect(screen.getByText("manageable webhooks")).toBeInTheDocument();
  });

  it("reports a failed permission check instead of claiming no access", () => {
    mocks.error = new Error("offline");
    renderAs();
    expect(screen.queryByText(/need the organization admin role/)).not.toBeInTheDocument();
  });
});
