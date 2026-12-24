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
});
vi.mock("@/lib/hooks", () => ({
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
});
