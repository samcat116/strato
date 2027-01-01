import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import AgentsPage from "./page";

const state = vi.hoisted(() => ({ org: "east", page: vi.fn() }));
vi.mock("@/providers", () => ({
  useOrganization: () => ({ currentOrg: { id: state.org } }),
}));
vi.mock("@/lib/hooks", () => ({
  useAgentPage: state.page,
  useInvalidateAgents: () => vi.fn(),
  usePermissions: () => ({ permissions: {} }),
}));
vi.mock("@/components/agents", () => ({
  AgentEnrollments: () => <div>Pending enrollment</div>,
  AgentTable: ({ agents }: { agents: { name: string }[] }) => <div>{agents[0]?.name}</div>,
  CreateEnrollmentDialog: () => null,
}));

afterEach(() => {
  cleanup();
  window.history.replaceState(null, "", "/");
});

it("keeps sparse pages navigable and drops cursors on search and organization changes", () => {
  window.history.replaceState(null, "", "/agents?filter=label:zone=a&filter=!annotation:old");
  const filters = ["label:zone=a", "!annotation:old"];
  state.page.mockImplementation((cursor: string) => ({
    data: cursor
      ? { items: [{ name: "east host", isOnline: true }] }
      : { items: [], nextCursor: "after-hidden" },
  }));
  const view = render(<AgentsPage />);
  expect(state.page).toHaveBeenLastCalledWith("", "", filters);
  expect(screen.getByText("Pending enrollment")).toBeTruthy();
  const next = () => fireEvent.click(screen.getByRole("button", { name: "Next page" }));
  next();
  expect(state.page).toHaveBeenLastCalledWith("after-hidden", "", filters);
  expect(screen.getByText("east host")).toBeTruthy();
  fireEvent.click(screen.getByRole("button", { name: "Previous page" }));
  expect(state.page).toHaveBeenLastCalledWith("", "", filters);
  next();
  fireEvent.change(screen.getByRole("searchbox"), { target: { value: "node" } });
  expect(state.page).toHaveBeenLastCalledWith("", "node", filters);
  next();
  fireEvent.click(screen.getByRole("button", { name: "Remove filter !annotation:old" }));
  expect(state.page).toHaveBeenLastCalledWith("", "node", ["label:zone=a"]);
  next();
  state.org = "west";
  view.rerender(<AgentsPage />);
  expect(state.page).toHaveBeenLastCalledWith("", "node", ["label:zone=a"]);
  expect(screen.queryByText("east host")).toBeNull();
});
