import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { AgentTable } from "./agent-table";
import { AgentUpdateAction } from "./agent-update-action";
import type { Agent } from "@/types/api";
const state = vi.hoisted(() => ({ admin: true, update: vi.fn(), permissions: vi.fn() }));
vi.mock("@/providers/organization-provider", () => ({
  useOrganization: () => ({ organizations: [] }),
}));
vi.mock("@/lib/hooks/use-permissions", () => ({ usePermissions: state.permissions }));
vi.mock("@/lib/hooks", () => ({
  useUpdateAgent: () => ({ mutateAsync: state.update }),
  usePermissions: () => ({ permissions: { manage: true } }),
}));
vi.mock("@/providers", () => ({ useAuth: () => ({ user: { isSystemAdmin: state.admin } }) }));
const agent = { id: "a1", name: "alpha", isOnline: true, updateAvailable: false } as Agent;
afterEach(() => {
  cleanup();
  vi.resetAllMocks();
  state.admin = true;
});
it("checks eligible agents in a batch and only offers updates on permitted hosts", () => {
  state.permissions.mockReturnValue({ permissions: { a1: true, a2: false } });
  const host = {
    ...agent,
    updateAvailable: true,
    status: "online",
    resources: { totalCPU: 2, availableCPU: 1, totalMemory: 4096, availableMemory: 2048 },
  } as Agent;
  render(
    <AgentTable agents={[host, { ...host, id: "a2" }, { ...host, id: "a3", isOnline: false }]} />
  );
  expect(state.permissions).toHaveBeenCalledExactlyOnceWith(
    ["a1", "a2"].map((id) => ({ key: id, action: "agent:manage", node: { type: "agent", id } }))
  );
  expect(screen.getAllByRole("button", { name: "Update" })).toHaveLength(1);
});
it("does not offer a custom update to non-admins", () => {
  state.admin = false;
  render(<AgentUpdateAction agent={agent} />);
  expect(screen.queryByRole("button")).toBeNull();
});
it("requires a verified checksum and version even without a configured release", async () => {
  state.update.mockResolvedValue({ targetVersion: "latest" });
  render(<AgentUpdateAction agent={agent} />);
  fireEvent.click(screen.getByText("Custom update"));
  const submit = screen.getByRole("button", { name: "Update" });
  expect(submit).toBeDisabled();
  const digest = "b".repeat(64);
  fireEvent.change(screen.getByLabelText("Artifact URL"), {
    target: { value: "https://example.org/build" },
  });
  fireEvent.change(screen.getByLabelText(/SHA-256/), { target: { value: digest } });
  fireEvent.change(screen.getByLabelText(/Version reported/), { target: { value: "latest" } });
  fireEvent.change(screen.getByLabelText("Artifact format"), { target: { value: "binary" } });
  expect(submit).toBeDisabled();
  fireEvent.click(screen.getByLabelText(/I verified/));
  expect(submit).toBeEnabled();
  fireEvent.change(screen.getByLabelText(/Version reported/), { target: { value: "build-1" } });
  expect(submit).toBeDisabled();
  fireEvent.click(screen.getByLabelText(/I verified/));
  fireEvent.click(submit);
  await waitFor(() =>
    expect(state.update).toHaveBeenCalledWith({
      id: "a1",
      force: false,
      artifactUrl: "https://example.org/build",
      sha256: digest,
      artifactKind: "binary",
      targetVersion: "build-1",
    })
  );
});
