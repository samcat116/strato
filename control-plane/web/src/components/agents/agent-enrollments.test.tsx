import { cleanup, render, screen, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { AgentEnrollments } from "./agent-enrollments";

const NOW = Date.parse("2026-12-22T12:00:00Z");
const enrollment = (agentName: string, isValid: boolean, expiresAt: string) => ({
  id: agentName,
  agentName,
  isUsed: false,
  isValid,
  expiresAt,
  organizationId: agentName === "lapsed" ? null : "org-1",
  organizationalUnitId: agentName === "lapsed" ? "folder-1" : null,
});
vi.mock("@/lib/hooks", () => ({
  // May manage the enrollments of the folder, and only list the others.
  usePermissions: (checks: { key: string; node: { id: string } }[]) => ({
    permissions: Object.fromEntries(
      checks.map((check) => [check.key, check.node.id === "folder-1"])
    ),
  }),
  useInvalidateAgents: () => vi.fn(),
  useAgentEnrollments: () => ({
    data: [
      enrollment("unclaimed", true, "2026-12-22T13:00:00Z"),
      enrollment("claimed", false, "2026-12-22T13:00:00Z"),
      enrollment("lapsed", false, "2026-12-22T11:00:00Z"),
    ],
    dataUpdatedAt: NOW,
    error: null,
  }),
}));

afterEach(cleanup);

describe("AgentEnrollments", () => {
  it("tells a host that is still installing from an expired enrollment", () => {
    render(<AgentEnrollments organizationId="org-1" />);
    const row = (name: string) =>
      within(screen.getByText(name).closest("tr") as HTMLElement);

    expect(row("unclaimed").getByText("Waiting for host")).toBeInTheDocument();
    expect(row("claimed").getByText("Installing")).toBeInTheDocument();
    expect(row("lapsed").getByText("Expired")).toBeInTheDocument();
  });

  it("offers to revoke only where the viewer may", () => {
    render(<AgentEnrollments organizationId="org-1" />);

    expect(
      screen.getAllByRole("button", { name: /Revoke enrollment/ }).map((button) => button.getAttribute("aria-label"))
    ).toEqual(["Revoke enrollment for lapsed"]);
  });
});
