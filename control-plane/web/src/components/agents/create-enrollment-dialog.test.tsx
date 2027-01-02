import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { CreateEnrollmentDialog } from "./create-enrollment-dialog";

const COMMAND = "curl -fsSL 'https://strato.test/install' | sudo bash -s -- 'enroll_v1_x'";

vi.mock("@/providers", () => ({
  useOrganization: () => ({ currentOrg: { id: "org-1", name: "Acme" } }),
}));
vi.mock("@/lib/hooks/use-sites", () => ({
  useSites: () => ({ data: [{ id: "site-1", name: "Home" }], isLoading: false }),
}));
vi.mock("@/lib/api/agents", () => ({
  agentsApi: {
    createEnrollment: () =>
      Promise.resolve({
        spiffeId: "spiffe://strato.test/agent/hv-01",
        trustDomain: "strato.test",
        spireServerAddress: "strato.test:8085",
        expiresAt: "2027-01-02T12:00:00Z",
        bootstrapCommand: COMMAND,
      }),
  },
}));

afterEach(cleanup);

describe("CreateEnrollmentDialog", () => {
  it("adds what sandboxes need to the command only when asked", async () => {
    render(<CreateEnrollmentDialog open onOpenChange={vi.fn()} />);
    fireEvent.change(screen.getByLabelText("Agent Name"), {
      target: { value: "hv-01" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Create Enrollment" }));

    await screen.findByText(COMMAND);
    const sandboxes = screen.getByLabelText("Run sandboxes on this host");
    fireEvent.click(sandboxes);
    expect(screen.getByText(`${COMMAND} --sandbox-guest`)).toBeInTheDocument();
    fireEvent.click(sandboxes);
    expect(screen.getByText(COMMAND)).toBeInTheDocument();
  });
});
