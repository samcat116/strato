import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, within } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { api } from "@/lib/api/client";
import { ResourceReport } from "./resource-reports";

vi.mock("@/lib/api/client", () => ({ api: { get: vi.fn() } }));
afterEach(() => {
  cleanup();
  vi.resetAllMocks();
});

function show(kind: "organization" | "quota") {
  render(
    <QueryClientProvider client={new QueryClient()}>
      <ResourceReport id="r1" name="QA" kind={kind} />
    </QueryClientProvider>
  );
  expect(api.get).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole("button"));
}

it("compares reservations and actual usage and reports VM breakdowns", async () => {
  const counts = {
    memoryGB: 3,
    storageGB: 5,
    vcpus: 4,
    vms: 2,
    sandboxes: 1,
    volumes: 3,
    networks: 1,
    loadBalancers: 2,
  };
  vi.mocked(api.get).mockResolvedValue({
    reserved: counts,
    actual: { ...counts, vcpus: 2 },
    limits: { maxVCPUs: 10, maxLoadBalancers: 5 },
    vmsByEnvironment: { prod: 2 },
    vmsByStatus: { Running: 2 },
  });
  show("quota");
  const cpu = await screen.findByRole("row", { name: /vCPUs/ });
  expect(
    within(cpu)
      .getAllByRole("cell")
      .map((c) => c.textContent)
  ).toEqual(["vCPUs", "4", "2", "10"]);
  expect(screen.getByText("prod")).toBeVisible();
  expect(screen.getByText("Running")).toBeVisible();
  expect(screen.getByText("Load balancers")).toBeVisible();
  expect(api.get).toHaveBeenCalledWith("/api/quotas/r1/usage", undefined, expect.any(AbortSignal));
});

it("shows over-limit resources and the permitted inventory", async () => {
  const detail = { used: 3, limit: 5, percentage: 60 };
  vi.mocked(api.get).mockImplementation(async (path) =>
    path.endsWith("/summary")
      ? {
          resourceUsage: { totalVCPUs: 5, totalMemoryGB: 10, totalStorageGB: 20, totalVMs: 1 },
          hierarchyStats: { totalOUs: 2, totalQuotas: 1, totalProjects: 1, maxDepth: 2 },
          quotaCompliance: [
            {
              quotaName: "Main",
              scope: "project",
              isEnabled: true,
              cpuCompliance: { used: 5, limit: 4, percentage: 125 },
              memoryCompliance: detail,
              vmCompliance: detail,
            },
          ],
        }
      : {
          summary: {
            vmsByEnvironment: { prod: 1 },
            vmsByProject: { Core: 1 },
            vmsByStatus: { Running: 1 },
          },
          vms: [{ id: "v1", name: "Worker", projectId: "p" }],
          projects: [{ id: "p", name: "Core", environments: ["prod"] }],
          organizationalUnits: [],
          quotas: [],
        }
  );
  show("organization");
  expect(await screen.findByText(/125%.*Over limit/)).toBeVisible();
  fireEvent.click(await screen.findByText("Virtual machines (1)"));
  expect(screen.getByRole("link", { name: "Worker" })).toHaveAttribute("href", "/vms/v1");
  expect(vi.mocked(api.get).mock.calls.map((call) => call[0])).toEqual([
    "/api/organizations/r1/resources/summary",
    "/api/organizations/r1/resources",
  ]);
});
