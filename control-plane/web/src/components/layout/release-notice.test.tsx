import { act, cleanup, render, screen, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { releaseApi, type ReleaseStatus } from "@/lib/api/release";
import { ReleaseNotice } from "./release-notice";

let isSystemAdmin = true;
let client: QueryClient;

vi.mock("@/providers", () => ({ useAuth: () => ({ user: { isSystemAdmin } }) }));

const newer: ReleaseStatus = {
  currentVersion: "v0.1.6",
  checkEnabled: true,
  updateAvailable: true,
  latestRelease: {
    version: "v0.1.7",
    url: "https://github.com/samcat116/strato/releases/tag/v0.1.7",
  },
};

function show(answer: () => Promise<ReleaseStatus>) {
  const status = vi.spyOn(releaseApi, "status").mockImplementation(answer);
  client = new QueryClient();
  render(
    <QueryClientProvider client={client}>
      <ReleaseNotice />
    </QueryClientProvider>
  );
  return status;
}

beforeEach(() => {
  isSystemAdmin = true;
});

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

it("leads to what a new release changes, and to its release notes", async () => {
  show(async () => newer);
  const link = await screen.findByRole("link", { name: /v0\.1\.7 is out/ });
  expect(link).toHaveAttribute("href", "/admin/updates");
  expect(link).toHaveAttribute("title", "Running v0.1.6");
  expect(screen.getByRole("link", { name: "Release notes" })).toHaveAttribute(
    "href",
    newer.latestRelease!.url
  );
});

it.each([
  ["the newest release runs", async () => ({ ...newer, updateAvailable: false })],
  [
    "GitHub can't be reached",
    async () => ({ currentVersion: "v0.1.6", checkEnabled: true, updateAvailable: false }),
  ],
  ["the request fails", () => Promise.reject(new Error("offline"))],
])("shows nothing when %s", async (_, answer) => {
  show(answer);
  await waitFor(() =>
    expect(client.getQueryState(["release"])?.status).toMatch(/success|error/)
  );
  // The query tells its component in a later task.
  await act(() => new Promise((resolve) => setTimeout(resolve, 10)));
  expect(screen.queryByRole("link")).toBeNull();
});

it("doesn't ask for anyone but system administrators", () => {
  isSystemAdmin = false;
  expect(show(async () => newer)).not.toHaveBeenCalled();
  expect(screen.queryByRole("link")).toBeNull();
});
