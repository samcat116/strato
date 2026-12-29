import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";

import { objectStorageApi, type ObjectStorageSpace } from "@/lib/api/object-storage";
import * as hooks from "@/lib/hooks";
import { ProjectObjectStorageCard } from "./project-object-storage-card";

const switchProject = vi.fn();
vi.mock("@/providers", () => ({ useProjectContext: () => ({ switchProject }) }));

const GIB = 1024 ** 3;
const space = (siteId: string, usage?: Partial<NonNullable<ObjectStorageSpace["usage"]>>) =>
  ({
    projectId: "p1",
    siteId,
    reservedGB: 100,
    status: "ready",
    usage: usage && {
      measuredAt: new Date(Date.now() - 180_000).toISOString(),
      bytes: 0,
      objects: 0,
      isNearlyFull: false,
      ...usage,
    },
  }) as ObjectStorageSpace;

function show(spaces: ObjectStorageSpace[]) {
  vi.spyOn(objectStorageApi, "list").mockResolvedValue(spaces);
  vi.spyOn(hooks, "useVisibleSites").mockReturnValue({
    data: ["east", "west", "north", "south"].map((name) => ({ id: name[0], name })),
  } as unknown as ReturnType<typeof hooks.useVisibleSites>);
  return render(
    <QueryClientProvider client={new QueryClient()}>
      <ProjectObjectStorageCard projectId="p1" />
    </QueryClientProvider>
  );
}

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

it("shows how much is in use, when that was measured, and what runs out", async () => {
  show([
    space("e", {
      bytes: 12.5 * GIB,
      objects: 1200,
      recentTraffic: { requests: 42, receivedBytes: 2 * GIB, sentBytes: 3 * GIB },
    }),
    space("w", { bytes: 85 * GIB, isNearlyFull: true }),
    space("n", { bytes: 100 * GIB, isNearlyFull: true }),
    space("s"),
  ]);
  const [, east, west, north, south] = await screen.findAllByRole("row");
  expect(east).toHaveTextContent("12.5 GiB of 100 GiB");
  expect(east).toHaveTextContent("Measured 3m ago");
  expect(east).toHaveTextContent("1,200422 GiB3 GiB");
  expect(screen.getByRole("progressbar", { name: "Space in use at east" })).toHaveAttribute(
    "aria-valuenow",
    "13"
  );
  expect(west).toHaveTextContent("Almost full");
  expect(west).toHaveTextContent("———");
  expect(north).toHaveTextContent("Uploads fail until you delete objects");
  expect(south).toHaveTextContent("Not measured yet");
});

it("opens the buckets of the project it is about", async () => {
  show([space("e")]);
  fireEvent.click(await screen.findByRole("link", { name: "View Buckets" }));
  expect(switchProject).toHaveBeenCalledWith("p1");
});

it("stays away from projects without object storage", async () => {
  const { container } = show([]);
  await waitFor(() => expect(objectStorageApi.list).toHaveBeenCalled());
  expect(container).toBeEmptyDOMElement();
});
