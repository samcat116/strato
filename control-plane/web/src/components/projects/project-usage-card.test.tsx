import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { projectsApi } from "@/lib/api/projects";
import { ProjectUsageCard } from "./project-usage-card";

const stats = {
  totalVMs: 3,
  vmsByEnvironment: { development: 1, production: 2, staging: 0 },
  resourceUsage: { totalVCPUs: 6, totalMemoryGB: 12.5, totalStorageGB: 150, totalVMs: 3 },
};

function renderCard() {
  render(
    <QueryClientProvider
      client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}
    >
      <ProjectUsageCard projectId="project-1" />
    </QueryClientProvider>
  );
}

describe("ProjectUsageCard", () => {
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("shows the totals and each environment, busiest first", async () => {
    vi.spyOn(projectsApi, "stats").mockResolvedValue(stats);
    renderCard();
    expect(screen.getByLabelText("Loading usage")).toBeInTheDocument();
    expect(await screen.findByText("12.5 GiB")).toBeInTheDocument();
    expect(screen.getByText("150 GiB")).toBeInTheDocument();
    expect(screen.getAllByRole("listitem").map((item) => item.textContent)).toEqual([
      "production2",
      "development1",
      "staging0",
    ]);
  });

  it("says when the project has no VMs", async () => {
    vi.spyOn(projectsApi, "stats").mockResolvedValue({
      ...stats,
      totalVMs: 0,
      vmsByEnvironment: { development: 0 },
    });
    renderCard();
    expect(await screen.findByText("This project has no VMs yet.")).toBeInTheDocument();
    expect(screen.queryByRole("listitem")).toBeNull();
  });

  it("reports a failure and tries again", async () => {
    vi.spyOn(projectsApi, "stats")
      .mockRejectedValueOnce(new Error("Service unavailable"))
      .mockResolvedValueOnce(stats);
    renderCard();
    expect(await screen.findByRole("alert")).toHaveTextContent("Unable to load usage.");
    fireEvent.click(screen.getByRole("button", { name: "Try again" }));
    expect(await screen.findByText("12.5 GiB")).toBeInTheDocument();
  });
});
