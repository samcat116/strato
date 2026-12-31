import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, within } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import {
  releaseApi,
  type ReleaseHost,
  type ReleaseHosts,
  type ReleaseStatus,
} from "@/lib/api/release";
import type { HostSetupChange } from "@/types/api";
import { hostEffects, stoppedWorkloads, summarize } from "./host-effects";
import { UpdatesPage } from "./updates-page";

const coreDNS: HostSetupChange = {
  id: "coredns",
  summary: "Update CoreDNS to 1.14.0",
  needsOperator: false,
};
const ovn: HostSetupChange = {
  id: "ovn",
  summary: "Update OVN to 26.09",
  interrupts: "VM networking stops for 5 to 10 seconds",
  needsOperator: true,
};

function host(changes: Partial<ReleaseHost> = {}): ReleaseHost {
  return {
    id: "h1",
    name: "host-1",
    version: "v0.1.6",
    state: "checked",
    autoUpdate: true,
    operatingSystem: "linux",
    runningVMs: 3,
    sandboxes: 0,
    obstacles: [],
    hostSetup: { mode: "managed", makesChanges: true, changes: [coreDNS, ovn] },
    ...changes,
  } as ReleaseHost;
}

const newer: ReleaseStatus = {
  currentVersion: "v0.1.6",
  checkEnabled: true,
  updateAvailable: true,
  latestRelease: { version: "v0.1.7", url: "https://example.com/v0.1.7" },
};

function show(hosts: ReleaseHosts, status: ReleaseStatus = newer) {
  vi.spyOn(releaseApi, "status").mockResolvedValue(status);
  vi.spyOn(releaseApi, "hosts").mockResolvedValue(hosts);
  render(
    <QueryClientProvider
      client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}
    >
      <UpdatesPage />
    </QueryClientProvider>
  );
}

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

it("says who makes each change, and what it interrupts", async () => {
  show({ version: "v0.1.7", hosts: [host()] });
  const row = (await screen.findByRole("link", { name: "host-1" })).closest("tr")!;
  const [mine, yours] = within(row).getAllByRole("list");
  expect(mine).toHaveTextContent(coreDNS.summary);
  expect(yours).toHaveTextContent(ovn.summary);
  expect(yours).toHaveTextContent(ovn.interrupts!);
  expect(screen.getByText("sudo strato-agent host setup")).toBeVisible();
  expect(screen.getByRole("link", { name: "Release Notes" })).toHaveAttribute(
    "href",
    newer.latestRelease!.url
  );
});

it("asks the hosts only when told to", async () => {
  const check = vi
    .spyOn(releaseApi, "checkHosts")
    .mockResolvedValue({ version: "v0.1.7", hosts: [] });
  show({ version: "v0.1.7", hosts: [host({ state: "unchecked", hostSetup: undefined })] });
  expect(await screen.findByText("Not checked yet")).toBeVisible();
  expect(check).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole("button", { name: "Check Hosts" }));
  await vi.waitFor(() => expect(check).toHaveBeenCalledOnce());
});

it("doesn't start a second check while hosts are looking", async () => {
  show({ version: "v0.1.7", hosts: [host({ state: "checking" })] });
  expect(await screen.findByRole("button", { name: "Checking Hosts" })).toBeDisabled();
});

it("has nothing to check when every host is current", async () => {
  show(
    { version: "v0.1.6", hosts: [host({ state: "current" })] },
    { ...newer, updateAvailable: false }
  );
  expect(await screen.findByText(/All hosts run v0\.1\.6/)).toBeVisible();
  expect(screen.queryByRole("button")).toBeNull();
});

it("leaves the control plane out when only hosts are behind", async () => {
  show({ version: "v0.1.7", hosts: [host()] }, { ...newer, updateAvailable: false });
  await screen.findByRole("link", { name: "host-1" });
  expect(screen.queryByText(/the control plane is updated/)).toBeNull();
});

it("leaves every change to the operator without automatic updates", () => {
  const { automatic, after } = hostEffects(host({ autoUpdate: false }));
  expect(automatic).toEqual([]);
  expect(after).toEqual([coreDNS, ovn]);
});

it("says once why Strato can't set a host up", async () => {
  const problem = "mode has the unknown value both";
  show({
    version: "v0.1.7",
    hosts: [
      host({
        obstacles: [
          { summary: `Strato can't set this host up: ${problem}`, stopsHostSetup: true },
        ],
        hostSetup: { mode: "managed", problem, changes: [], recentChanges: [] },
      }),
    ],
  });
  expect(await screen.findAllByText(new RegExp(problem))).toHaveLength(1);
  expect(screen.getByText(/1 can't be updated before something is fixed/)).toBeVisible();
});

it("asks for what the update needs before it, not after it", async () => {
  const obstacles = [{ summary: "OVN is too old", changeId: "ovn" }];
  const { before, after } = hostEffects(host({ obstacles }));
  expect(before).toEqual([ovn]);
  expect(after).toEqual([]);
  show({ version: "v0.1.7", hosts: [host({ obstacles })] });
  expect(await screen.findByText("You do this before the update")).toBeVisible();
  expect(screen.queryByText("sudo strato-agent host setup")).toBeNull();
  expect(screen.getByText(/download the new version's agent/)).toBeVisible();
});

it("leaves out newer packages that wait with or without the update", () => {
  const update = {
    id: "ovn-host-update",
    summary: "Update OVN.",
    needsOperator: true,
    updatesPackages: true,
  };
  const hostSetup = { mode: "managed", changes: [update], recentChanges: [] };
  expect(hostEffects(host({ hostSetup })).after).toEqual([]);
  const obstacles = [{ summary: "OVN is too old", changeId: update.id }];
  expect(hostEffects(host({ hostSetup, obstacles })).before).toEqual([update]);
});

it("doesn't send anyone to a setup that a conflict stops", async () => {
  const conflict = "Update it with the host's packages.";
  show({
    version: "v0.1.7",
    hosts: [
      host({
        obstacles: [{ summary: "OVN is too old", changeId: "ovn" }],
        hostSetup: {
          mode: "managed",
          makesChanges: true,
          changes: [{ ...ovn, conflict }],
          recentChanges: [],
        },
      }),
    ],
  });
  expect(await screen.findByText(conflict)).toBeVisible();
  expect(screen.queryByText(/download the new version's agent/)).toBeNull();
});

it("keeps the control plane's update when only that is behind", async () => {
  show({ version: "v0.1.7", hosts: [host({ state: "current" })] });
  expect(await screen.findByText(/the control plane is updated/)).toBeVisible();
  expect(screen.queryByText(/agent restarts once/)).toBeNull();
  expect(screen.queryByText(/nothing to update/)).toBeNull();
});

it("names the workloads that the restart stops", () => {
  expect(stoppedWorkloads(host())).toEqual([]);
  expect(stoppedWorkloads(host({ sandboxes: 1 }))).toEqual(["1 sandbox may not survive."]);
  expect(stoppedWorkloads(host({ operatingSystem: "macos" }))).toEqual([
    "3 running or paused VMs shut down and have to boot again.",
  ]);
});

it("sums up the hosts that answered", () => {
  expect(summarize([host({ state: "offline" })])).toBeNull();
  expect(
    summarize([
      host(),
      host({
        hostSetup: { mode: "managed", makesChanges: true, changes: [], recentChanges: [] },
      }),
      host({ state: "offline" }),
    ])
  ).toBe("1 of 2 checked hosts changes besides the agent. 1 needs you.");
  expect(summarize([host({ hostSetup: undefined })])).toBe("What changes on 1 host isn't known.");
});
