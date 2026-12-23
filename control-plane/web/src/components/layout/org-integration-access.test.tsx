import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import type { ActionCheckItem } from "@/types/api";
import { OrgIntegrationAccess } from "./org-integration-access";

const mocks = vi.hoisted(() => ({
  allowed: new Set<string>(),
  error: null as Error | null,
  isLoading: false,
}));

vi.mock("@/lib/hooks", () => ({
  usePermissions: (checks: ActionCheckItem[]) => ({
    permissions: Object.fromEntries(
      checks.map((check) => [check.key, mocks.allowed.has(`${check.action}@${check.node.id}`)])
    ),
    isLoading: mocks.isLoading,
    error: mocks.error,
    refetch: vi.fn(),
  }),
}));

const renderAs = (...allowed: string[]) => {
  mocks.allowed = new Set(allowed);
  render(
    <OrgIntegrationAccess orgId="org" service="scim" resource="SCIM tokens">
      {({ canManage }) => <div>{canManage ? "manageable" : "read-only"}</div>}
    </OrgIntegrationAccess>
  );
};

describe("OrgIntegrationAccess", () => {
  afterEach(() => {
    cleanup();
    mocks.error = null;
    mocks.isLoading = false;
  });

  it("hides the integration from someone who cannot read it", () => {
    renderAs("scim:manage@org", "org:update@org");
    expect(screen.getByText(/don't have permission to view SCIM tokens/)).toBeInTheDocument();
    expect(screen.queryByText("manageable")).not.toBeInTheDocument();
  });

  it("keeps the integration visible when only reading is allowed", () => {
    renderAs("scim:read@org");
    expect(screen.getByText("read-only")).toBeInTheDocument();
  });

  it("offers management on the manage action", () => {
    renderAs("scim:read@org", "scim:manage@org");
    expect(screen.getByText("manageable")).toBeInTheDocument();
  });

  it("does not claim missing access while loading or after a failed check", () => {
    mocks.isLoading = true;
    renderAs();
    expect(screen.queryByText(/don't have permission/)).not.toBeInTheDocument();
    cleanup();

    mocks.isLoading = false;
    mocks.error = new Error("offline");
    renderAs();
    expect(screen.queryByText(/don't have permission/)).not.toBeInTheDocument();
  });
});
