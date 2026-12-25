import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { sitesApi } from "@/lib/api/sites";
import * as hooks from "@/lib/hooks/use-agents";
import * as confirmation from "@/providers/confirmation-provider";
import type { Agent, CephCluster, Site } from "@/types/api";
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
      notices: [],
      hosts: [
        { agentId: "a", name: "host-a", isStorageController: true, isAuthorized: false },
        { agentId: "b", name: "host-b", isStorageController: false, isAuthorized: false },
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
  const open = (agents: Agent[]) => {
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
      })
    );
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
              { agentId: "a", name: "host-a", isStorageController: true, isAuthorized: true },
              {
                agentId: "b",
                name: "host-b",
                isStorageController: false,
                isAuthorized: false,
                issue: "cephadm is not installed",
              },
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
    expect(screen.queryByLabelText("Create it on another host")).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Forget Cluster" }));
    await waitFor(() => expect(remove).toHaveBeenCalledWith("s1", true));
  });
});
