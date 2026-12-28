import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { sitesApi } from "@/lib/api/sites";
import * as hooks from "@/lib/hooks/use-agents";
import * as deviceHooks from "@/lib/hooks/use-storage-devices";
import * as confirmation from "@/providers/confirmation-provider";
import type { Agent, CephCluster, CephClusterHost, CephProjectAccess, Site, StorageDevice } from "@/types/api";
import { ManagedCephAccessPanel } from "./managed-ceph-access";
import { CreateManagedCephClusterForm, ManagedCephClusterPanel } from "./managed-ceph-cluster";

const site = { id: "s1", name: "Lab" } as Site;

const agent = (name: string, missing?: string, more: Partial<Agent> = {}) =>
  ({
    id: name,
    name,
    siteId: "s1",
    status: "online",
    dependencyObservations: [
      { id: "ceph_cluster", reason: missing ? { code: "missing_binary", message: missing } : undefined },
    ],
    ...more,
  }) as Agent;

const host = (id: string, more: Partial<CephClusterHost> = {}): CephClusterHost => ({
  agentId: id,
  name: `host-${id}`,
  isOnline: true,
  isStorageController: false,
  isMember: false,
  runsMonitor: false,
  isAuthorized: false,
  disks: [],
  ...more,
});

type Managed = Parameters<typeof ManagedCephClusterPanel>[0]["cluster"];

const cluster = (management: Partial<Managed["management"]> = {}, more: Partial<CephCluster> = {}) =>
  ({
    siteId: "s1",
    fsid: "f",
    managed: true,
    monEndpoints: [],
    health: "unknown",
    capacity: { state: "unobserved", admissionCeilingRatio: 0.8, acceptsNewStorage: true },
    ...more,
    management: {
      conditions: { converged: false, targetGeneration: 1, observedGeneration: 0 },
      containerImage: "ceph:v20",
      replicaCount: 3,
      notices: [],
      hosts: [
        host("a", { isStorageController: true }),
        host("b"),
      ],
      ...management,
    },
  }) as Managed;

function show(element: React.ReactElement) {
  render(<QueryClientProvider client={new QueryClient()}>{element}</QueryClientProvider>);
}

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe("CreateManagedCephClusterForm", () => {
  const open = (agents: Agent[], devices: Partial<StorageDevice>[] = []) => {
    vi.spyOn(deviceHooks, "useStorageDevices").mockReturnValue({ data: devices } as ReturnType<
      typeof deviceHooks.useStorageDevices
    >);
    vi.spyOn(hooks, "useAgents").mockReturnValue({ data: agents } as ReturnType<typeof hooks.useAgents>);
    const create = vi.spyOn(sitesApi, "createManagedCephCluster").mockResolvedValue(cluster());
    show(<CreateManagedCephClusterForm site={site} onClose={() => {}} />);
    return create;
  };
  const submit = () => screen.getByRole<HTMLButtonElement>("button", { name: "Create Cluster" });

  it("shows what each host of the site lacks and offers only ready ones", async () => {
    const create = open([
      agent("ready"),
      agent("lacking", "cephadm is not installed"),
      agent("gone", undefined, { status: "offline" }),
      agent("elsewhere", undefined, { siteId: "s2" }),
    ]);
    screen.getByText("cephadm is not installed");
    screen.getByText("Offline");
    expect(screen.queryByText("elsewhere")).toBeNull();
    const select = screen.getByLabelText<HTMLSelectElement>("Storage controller");
    expect(within(select).getAllByRole("option").map((option) => option.textContent)).toEqual([
      "Choose automatically",
      "ready",
    ]);
    fireEvent.change(select, { target: { value: "ready" } });
    fireEvent.change(screen.getByLabelText("Replication network (optional)"), {
      target: { value: " 10.20.0.0/24 " },
    });
    fireEvent.click(submit());
    await waitFor(() =>
      expect(create).toHaveBeenCalledWith("s1", {
        storageControllerAgentId: "ready",
        clusterNetwork: "10.20.0.0/24",
        replicaCount: 3,
      })
    );
  });

  it("keeps a single copy only when asked to, and says what that means", async () => {
    const create = open([agent("ready")]);
    fireEvent.click(screen.getByRole("button", { name: "About Copies of everything" }));
    expect(screen.getByRole("tooltip").textContent).toMatch(/volumes need three hosts with a disk/);
    fireEvent.change(screen.getByLabelText("Copies of everything"), { target: { value: "1" } });
    screen.getByText(/A disk that breaks takes the volumes of all projects with it/);
    fireEvent.click(submit());
    await waitFor(() => expect(create).toHaveBeenCalledWith("s1", expect.objectContaining({ replicaCount: 1 })));
  });

  it("names the disks that Ceph is going to erase", () => {
    const disk = { agentId: "ready", devicePath: "/dev/sdb", osdEligible: true, present: true };
    open([agent("ready")], [disk, { ...disk, devicePath: "/dev/sdc", osdEligible: false }]);
    screen.getByText(/takes and erases the disk that is already marked for it at this site: \/dev\/sdb on ready\./);
  });

  it("can't be sent while no host is ready", () => {
    open([agent("lacking", "cephadm is not installed")]);
    expect(submit().disabled).toBe(true);
  });
});

describe("ManagedCephClusterPanel", () => {
  it("shows the storage controller's progress and lets another host take over", async () => {
    const update = vi.spyOn(sitesApi, "updateStorageController").mockResolvedValue(cluster());
    show(
      <ManagedCephClusterPanel
        site={site}
        cluster={cluster({
          conditions: {
            converged: false,
            targetGeneration: 1,
            observedGeneration: 0,
            phase: "creating the cluster",
          },
        })}
        onClose={() => {}}
      />
    );
    screen.getByText(/creating the cluster…/);
    fireEvent.change(screen.getByLabelText("Create it on another host"), { target: { value: "b" } });
    await waitFor(() => expect(update).toHaveBeenCalledWith("s1", "b"));
  });

  it("shows health and hosts of a finished cluster, and only forgets it", async () => {
    vi.spyOn(confirmation, "confirmAction").mockResolvedValue(true);
    const remove = vi.spyOn(sitesApi, "deleteCephCluster").mockResolvedValue();
    show(
      <ManagedCephClusterPanel
        site={site}
        cluster={cluster(
          {
            bootstrappedAt: "2026-12-24T00:00:00Z",
            storageControllerIssue: "Storage controller 'a' is offline",
            notices: ["The cluster has one monitor"],
            hosts: [
              host("a", { isStorageController: true, isAuthorized: true, isMember: true, runsMonitor: true }),
              host("b", { issue: "cephadm is not installed" }),
            ],
          },
          {
            health: "warning",
            monEndpoints: ["v2:10.0.0.1:3300"],
            status: {
              checks: [{ code: "TOO_FEW_OSDS", severity: "warning", summary: "OSD count 0 < 3" }],
              monCount: 1,
              monQuorumCount: 1,
              osdCount: 0,
              osdUpCount: 0,
              osdInCount: 0,
            },
          }
        )}
        onClose={() => {}}
      />
    );
    screen.getByText("Warning");
    screen.getByText("TOO_FEW_OSDS");
    screen.getByText("Storage controller 'a' is offline.");
    screen.getByText("The cluster has one monitor.");
    screen.getByText("cephadm is not installed");
    screen.getByText("v2:10.0.0.1:3300");
    expect(screen.queryByLabelText("Move the storage controller")).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Forget Cluster" }));
    await waitFor(() => expect(remove).toHaveBeenCalledWith("s1", true));
  });

  it("shows each host's disks, and moves the storage controller only to a host with a monitor", async () => {
    const update = vi.spyOn(sitesApi, "updateStorageController").mockResolvedValue(cluster());
    const member = { isMember: true, isAuthorized: true };
    show(
      <ManagedCephClusterPanel
        site={site}
        cluster={cluster({
          bootstrappedAt: "2026-12-24T00:00:00Z",
          pool: { name: "strato", replicaCount: 3, storedBytes: 5 * 2 ** 30, availableBytes: 90 * 2 ** 30 },
          hosts: [
            host("a", {
              ...member,
              isStorageController: true,
              runsMonitor: true,
              disks: [
                {
                  deviceId: "d1",
                  devicePath: "/dev/sdb",
                  sizeBytes: 100 * 2 ** 30,
                  usedBytes: 7 * 2 ** 30,
                  osdId: 0,
                  state: "up",
                },
                { deviceId: "d2", devicePath: "/dev/sdc", sizeBytes: 2 ** 30, state: "waiting", issue: "No name" },
                { osdId: 4, sizeBytes: 2 ** 30, state: "down" },
              ],
            }),
            host("b", { ...member, runsMonitor: true }),
            host("c", member),
          ],
        }, {
          status: { checks: [], monCount: 1, monQuorumCount: 1, osdCount: 2, osdUpCount: 1, osdInCount: 1 },
        })}
        onClose={() => {}}
      />
    );
    screen.getByText("7 GiB of 100 GiB used · OSD 0");
    screen.getByText("No name.");
    screen.getByText("Unknown disk");
    screen.getByText("Room left, with 3 copies");
    expect(screen.getAllByText("Part of the cluster, without disks")).toHaveLength(2);
    const select = screen.getByLabelText<HTMLSelectElement>("Move the storage controller");
    expect(within(select).getAllByRole("option").map((option) => option.textContent)).toEqual([
      "Choose a host…",
      "host-b",
    ]);
    fireEvent.change(select, { target: { value: "b" } });
    await waitFor(() => expect(update).toHaveBeenCalledWith("s1", "b"));
  });
});

describe("operating a cluster", () => {
  const member = { isMember: true, isAuthorized: true };
  const disk = { devicePath: "/dev/sdb", sizeBytes: 2 ** 30, usedBytes: 0 };
  const open = (management: Partial<Managed["management"]>, more: Partial<CephCluster> = {}) => {
    const confirm = vi.spyOn(confirmation, "confirmAction").mockResolvedValue(true);
    show(
      <ManagedCephClusterPanel
        site={site}
        cluster={cluster({ bootstrappedAt: "2026-12-24T00:00:00Z", ...management }, more)}
        onClose={() => {}}
      />
    );
    return confirm;
  };
  const choose = async (menu: string, item: string) => {
    fireEvent.keyDown(screen.getByRole("button", { name: menu }), { key: "Enter" });
    fireEvent.click(await screen.findByRole("menuitem", { name: item }));
  };

  it("replaces a broken disk, and calls off the removal of another", async () => {
    const remove = vi.spyOn(sitesApi, "removeCephDisk").mockResolvedValue(cluster());
    const keep = vi.spyOn(sitesApi, "keepCephDisk").mockResolvedValue(cluster());
    const confirm = open({
      hosts: [
        host("a", {
          ...member,
          disks: [
            { ...disk, deviceId: "d1", osdId: 3, state: "down" },
            { ...disk, deviceId: "d2", osdId: 4, state: "leaving", remainingGroups: 7 },
            { sizeBytes: 2 ** 30, osdId: 5, state: "replaceable" },
          ],
        }),
      ],
    });
    screen.getByText(/OSD 4 · 7 placement groups to move/);
    screen.getByText("Empty slot");
    screen.getByText("Waiting for a new disk");
    await choose("Actions for OSD 3 of host-a", "Replace Disk…");
    await waitFor(() => expect(remove).toHaveBeenCalledWith("s1", 3, true));
    expect(confirm.mock.calls[0][0]).toMatchObject({ description: expect.stringContaining("isn't erased") });
    await choose("Actions for OSD 4 of host-a", "Keep Disk");
    await waitFor(() => expect(keep).toHaveBeenCalledWith("s1", 4));
  });

  it("doesn't offer to give up the only copy", () => {
    const hosts = [
      host("a", { ...member, disks: [{ ...disk, deviceId: "d1", osdId: 3, state: "down" }] }),
      host("b", { ...member, isOnline: false, disks: [{ ...disk, deviceId: "d2", osdId: 4, state: "down" }] }),
      host("c", { ...member, isOnline: false }),
    ];
    open({ replicaCount: 1, hosts });
    expect(screen.queryByRole("button", { name: "Actions for OSD 3 of host-a" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Actions for host-b" })).toBeNull();
    screen.getByRole("button", { name: "Actions for host-c" });
  });

  it("goes from one copy to three once three hosts have a disk", async () => {
    const update = vi.spyOn(sitesApi, "updateCephReplicaCount").mockResolvedValue(cluster());
    const withDisk = (id: string, osdId: number) =>
      host(id, { ...member, disks: [{ ...disk, deviceId: id, osdId, state: "up" }] });
    const pool = { name: "strato", replicaCount: 1, storedBytes: 0, availableBytes: 2 ** 30 };
    const status = { checks: [], monCount: 1, monQuorumCount: 1, osdCount: 1, osdUpCount: 1, osdInCount: 1 };
    open({ replicaCount: 1, pool, hosts: [withDisk("a", 0)] }, { status });
    screen.getByText("Room left, with a single copy");
    screen.getByText(/There is 1 now/);
    const button = () => screen.getByRole<HTMLButtonElement>("button", { name: "Keep Three Copies…" });
    expect(button().disabled).toBe(true);
    cleanup();

    open({ replicaCount: 1, hosts: [withDisk("a", 0), withDisk("b", 1), withDisk("c", 2)] });
    fireEvent.click(button());
    await waitFor(() => expect(update).toHaveBeenCalledWith("s1", 3));
    cleanup();

    open({ hosts: [withDisk("a", 0)] });
    expect(screen.queryByText("Copies of everything")).toBeNull();
  });

  it("takes a host out, gives up one that is offline, and never the storage controller", async () => {
    const remove = vi.spyOn(sitesApi, "removeCephHost").mockResolvedValue(cluster());
    const keep = vi.spyOn(sitesApi, "keepCephHost").mockResolvedValue(cluster());
    open({
      hosts: [
        host("a", { ...member, isStorageController: true }),
        host("b", member),
        host("c", { ...member, isOnline: false }),
        host("d", { ...member, departure: { isLost: false, isDone: false, remainingDaemons: 2 } }),
        host("e", { departure: { isLost: false, isDone: true } }),
      ],
    });
    expect(screen.queryByRole("button", { name: "Actions for host-a" })).toBeNull();
    screen.getByText("Leaving the cluster · 2 daemons left");
    screen.getByText("Taken out of the cluster");
    await choose("Actions for host-b", "Take Host Out…");
    await waitFor(() => expect(remove).toHaveBeenCalledWith("s1", "b", false));
    await choose("Actions for host-c", "Give Up Lost Host…");
    await waitFor(() => expect(remove).toHaveBeenCalledWith("s1", "c", true));
    await choose("Actions for host-e", "Let It In Again");
    await waitFor(() => expect(keep).toHaveBeenCalledWith("s1", "e"));
  });

  it("upgrades to another image", async () => {
    const upgrade = vi.spyOn(sitesApi, "upgradeCephCluster").mockResolvedValue(cluster());
    open({ version: "20.2.6" });
    screen.getByText("To another image. The cluster runs 20.2.6.");
    fireEvent.change(screen.getByLabelText("Upgrade Ceph"), { target: { value: " ceph:v21 " } });
    fireEvent.click(screen.getByRole("button", { name: "Upgrade" }));
    await waitFor(() => expect(upgrade).toHaveBeenCalledWith("s1", "ceph:v21"));
  });

  it("shows why an upgrade stopped, and goes on with it", async () => {
    const upgrade = vi.spyOn(sitesApi, "upgradeCephCluster").mockResolvedValue(cluster());
    open({ upgrade: { containerImage: "ceph:v21", progress: "3/9 daemons upgraded", error: "Pull failed" } });
    screen.getByText("The upgrade stopped · 3/9 daemons upgraded");
    screen.getByText("Pull failed");
    fireEvent.click(screen.getByRole("button", { name: "Try Again" }));
    await waitFor(() => expect(upgrade).toHaveBeenCalledWith("s1", "ceph:v21"));
  });

  it("shows what Ceph is moving and warns before the cluster is full", () => {
    open(
      {},
      {
        capacity: { state: "near_full", admissionCeilingRatio: 0.85, acceptsNewStorage: false },
        status: {
          checks: [],
          monCount: 3,
          monQuorumCount: 3,
          osdCount: 3,
          osdUpCount: 3,
          osdInCount: 3,
          recovery: { totalCopies: 1000, missingCopies: 25, misplacedCopies: 0, bytesPerSecond: 2 ** 20 },
        },
      }
    );
    screen.getByText("2.5% of all copies are missing and being made anew · 1 MiB/s");
    screen.getByText(/takes no new volumes/);
  });
});

describe("ManagedCephAccessPanel", () => {
  const access = (isReady: boolean) =>
    ({ projectId: "p", isReady, storagePool: { name: "Shop on Lab", mode: "ceph" } }) as CephProjectAccess;
  const open = (current: CephProjectAccess | null, hasPool = true, replicaCount = 3) => {
    vi.spyOn(sitesApi, "getCephProjectAccess").mockResolvedValue(current as CephProjectAccess);
    show(
      <ManagedCephAccessPanel
        siteId="s1"
        project={{ id: "p", name: "Shop" }}
        hasPool={hasPool}
        replicaCount={replicaCount}
        picker={null}
        onClose={() => {}}
      />
    );
  };

  it("gives a project access and says when it can be used", async () => {
    const grant = vi.spyOn(sitesApi, "grantManagedCephAccess").mockResolvedValue(access(false));
    open(null);
    fireEvent.click(await screen.findByRole("button", { name: "Give Access" }));
    await screen.findByText("The storage controller is telling the cluster about the project.");
    expect(grant).toHaveBeenCalledWith("s1", "p");
  });

  it("takes access away without asking for proof that a key was revoked", async () => {
    vi.spyOn(confirmation, "confirmAction").mockResolvedValue(true);
    const remove = vi.spyOn(sitesApi, "deleteCephProjectAccess").mockResolvedValue();
    open(access(true));
    await screen.findByText("The project can keep volumes in this storage pool.");
    fireEvent.click(screen.getByRole("button", { name: "Remove Access" }));
    await waitFor(() => expect(remove).toHaveBeenCalledWith("s1", "p", false));
  });

  it("offers nothing while the cluster can't hold volumes", async () => {
    open(null, false);
    await screen.findByText("Projects can get access once three hosts have a disk in the cluster.");
    expect(screen.getByRole<HTMLButtonElement>("button", { name: "Give Access" }).disabled).toBe(true);
    cleanup();
    open(null, false, 1);
    await screen.findByText("Projects can get access once a host has a disk in the cluster.");
  });
});
