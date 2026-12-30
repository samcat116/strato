import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { api } from "@/lib/api/client";
import { PrincipalChecks } from "./principal-checks";
import { DecisionsSection } from "./decisions-section";

vi.mock("@/lib/api/client", () => ({ api: { post: vi.fn(), get: vi.fn() } }));
vi.mock("@/providers", () => ({
  useAuth: () => ({ user: { isSystemAdmin: true } }),
  useOrganization: () => ({ currentOrg: { id: "org" } }),
  useProjectContext: () => ({ currentProject: { id: "proj" } }),
}));
vi.mock("@/lib/hooks", () => ({
  useUsers: () => ({ data: [] }),
  usePeople: () => ({ data: [] }),
  useGroups: () => ({ data: [] }),
  useActionCatalog: () => ({ data: [] }),
  useHierarchy: () => ({
    data: {
      organization: {
        id: "org",
        name: "Org",
        projects: [{ id: "proj", name: "Core" }],
        organizationalUnits: [],
      },
    },
  }),
}));
vi.mock("@/lib/hooks/use-project-integrations", () => ({
  useServiceAccounts: () => ({ data: [] }),
}));
vi.mock("@/lib/hooks/use-workload-registrations", () => ({
  useWorkloadRegistrations: () => ({ data: [] }),
}));
afterEach(() => {
  cleanup();
  vi.resetAllMocks();
});

it("sends a principal and multiple keyed checks and clears outdated results", async () => {
  vi.mocked(api.post).mockResolvedValue({ results: { "0": true, "1": false } });
  render(
    <QueryClientProvider client={new QueryClient()}>
      <PrincipalChecks />
    </QueryClientProvider>
  );
  fireEvent.change(screen.getByLabelText("Principal type"), { target: { value: "workload" } });
  fireEvent.change(screen.getByLabelText("Principal ID"), { target: { value: "worker" } });
  fireEvent.click(screen.getByText("Add check"));
  const checks = ["project:read", "project:update"].map((action, index) => {
    fireEvent.change(screen.getAllByLabelText("Action")[index], { target: { value: action } });
    fireEvent.change(screen.getAllByLabelText("Project")[index], { target: { value: "proj" } });
    return { key: String(index), action, node: { type: "project", id: "proj" } };
  });
  fireEvent.click(screen.getByRole("button", { name: "Check permissions" }));
  expect(await screen.findByText("Allowed")).toBeVisible();
  expect(screen.getByText("Denied")).toBeVisible();
  expect(api.post).toHaveBeenCalledWith(
    "/api/authorization/check",
    { checks, principal: { type: "workload", id: "worker" } },
    undefined
  );
  fireEvent.change(screen.getByLabelText("Principal ID"), { target: { value: "other" } });
  expect(screen.queryByText("Allowed")).toBeNull();
});

it("pages by the last visible decision ID across tied timestamps and stops on a full final page", async () => {
  const rows = Array.from({ length: 200 }, (_, i) => ({
    id: crypto.randomUUID(),
    createdAt: "2026-01-01T12:01:12Z",
    subject: "user",
    decision: "allow",
    action: i < 100 ? "vm:exec" : "vm:update",
  }));
  vi.mocked(api.get)
    .mockResolvedValueOnce(rows.slice(0, 101))
    .mockResolvedValueOnce(rows.slice(100));
  render(
    <QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { staleTime: Infinity } } })}>
      <DecisionsSection />
    </QueryClientProvider>
  );
  expect(await screen.findAllByText("vm:exec")).toHaveLength(100);
  expect(screen.queryByText("vm:update")).toBeNull();
  expect(screen.getByText("Newer")).toBeDisabled();
  fireEvent.click(screen.getByText("Older"));
  expect(await screen.findAllByText("vm:update")).toHaveLength(100);
  expect(api.get).toHaveBeenLastCalledWith(
    "/api/iam/decision-logs",
    { limit: "101", beforeId: rows[99].id },
    expect.any(AbortSignal)
  );
  expect(screen.getByText("Older")).toBeDisabled();
  fireEvent.click(screen.getByText("Newer"));
  expect(await screen.findAllByText("vm:exec")).toHaveLength(100);
});
