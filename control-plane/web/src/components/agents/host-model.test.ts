import { describe, expect, it } from "vitest";

import type { HostNetworkPort, Sandbox, VM } from "@/types/api";
import {
  formatBitRate,
  formatCores,
  hostWorkloads,
  mainPort,
  portLink,
  portRole,
  squares,
  unitsPerSquare,
  workloadShare,
} from "./host-model";

const port = (fields: Partial<HostNetworkPort> = {}): HostNetworkPort => ({
  name: "enp3s0",
  linkUp: true,
  addresses: [],
  carriesVmUplink: false,
  carriesTunnels: false,
  carriesDefaultRoute: false,
  ...fields,
});

const vm = (fields: Partial<VM>) =>
  ({ id: fields.name, status: "Running", hypervisorId: "HOST-1", cpu: 2, memory: 4, ...fields }) as VM;

describe("workloads of a host", () => {
  const workloads = hostWorkloads(
    "host-1",
    [
      vm({ name: "a-stopped", status: "Shutdown" }),
      vm({ name: "web-10" }),
      vm({ name: "web-2" }),
      vm({ name: "z-failed", status: "Error" }),
      vm({ name: "elsewhere", hypervisorId: "host-2" }),
      vm({ name: "unplaced", hypervisorId: undefined }),
    ],
    [
      {
        id: "box", name: "box", status: "Running", hypervisorId: "host-1", cpus: 4, memory: 8,
        admittedReservation: { cpuMicroUnits: 500_000 }, effectiveMemoryReservationBytes: 6,
      } as Sandbox,
    ]
  );

  it("lists failed ones first, then running ones, by name", () => {
    expect(workloads.map(({ name, status }) => [name, status])).toEqual([
      ["z-failed", "Error"],
      ["box", "Running"],
      ["web-2", "Running"],
      ["web-10", "Running"],
      ["a-stopped", "Stopped"],
    ]);
    expect(workloads[1]).toMatchObject({
      cpus: 4, reservedCPUs: 0.5, memoryBytes: 8, reservedMemoryBytes: 6,
    });
  });

  it("puts each share after the ones above it", () => {
    const share = (id: string | null, used: number) =>
      workloadShare(workloads, id, (w) => w.reservedCPUs, used);
    expect(share("web-2", 8)).toEqual({ start: 2.5, end: 4.5 });
    expect(share(null, 8)).toBeNull();
    // The agent hasn't counted the newest workload yet.
    expect(share("a-stopped", 6)).toEqual({ start: 4, end: 6 });
    expect(share("a-stopped", 1)).toEqual({ start: 0, end: 1 });
  });
});

describe("squares", () => {
  it("fills a square in part", () => {
    expect(squares(4, 2.5, { start: 0.5, end: 1.5 }, 1)).toEqual([
      { used: 1, highlight: { start: 0.5, end: 1 } },
      { used: 1, highlight: { start: 0, end: 0.5 } },
      { used: 0.5, highlight: null },
      { used: 0, highlight: null },
    ]);
  });

  it("stands for more on a big host", () => {
    expect(unitsPerSquare(32, 128)).toBe(1);
    expect(unitsPerSquare(384, 128)).toBe(4);
    expect(squares(384, 6, null, 4)).toHaveLength(96);
    expect(squares(384, 6, null, 4)[1].used).toBe(0.5);
  });
});

describe("ports", () => {
  it("says what each is for", () => {
    expect(portRole(port({ carriesVmUplink: true }))).toBe("VM uplink");
    expect(portRole(port({ carriesDefaultRoute: true, carriesTunnels: true }))).toBe("Host and tunnels");
    expect(
      portRole(port({ carriesVmUplink: true, carriesDefaultRoute: true, carriesTunnels: true }))
    ).toBe("VM uplink, host and tunnels");
    expect(portRole(port())).toBe("Not used by Strato");
    expect(portRole(port({ linkUp: false }))).toBe("Free");
    // The agent couldn't read the host's addresses, so it can't tell.
    expect(portRole(port({ addresses: undefined }))).toBe("");
  });

  it("says how the link is", () => {
    expect(portLink(port({ speedMbps: 2500 }))).toBe("2.5 Gb/s");
    expect(portLink(port())).toBe("Link up");
    expect(portLink(port({ linkUp: false }))).toBe("No link");
    expect(portLink(port({ linkUp: false, carriesTunnels: true }))).toBe("Link down");
  });

  it("describes the VM uplink first", () => {
    const host = port({ name: "host", carriesDefaultRoute: true });
    const uplink = port({ name: "uplink", carriesVmUplink: true });
    expect(mainPort([port(), host, uplink])).toBe(uplink);
    expect(mainPort([port(), host])).toBe(host);
    expect(mainPort([])).toBeUndefined();
  });

  it("formats rates and cores", () => {
    expect(formatBitRate(642_300_000)).toBe("642.3 Mb/s");
    expect(formatBitRate(1_800)).toBe("2 kb/s");
    expect(formatBitRate(0)).toBe("0 b/s");
    expect(formatCores(1)).toBe("1 core");
    expect(formatCores(0.5)).toBe("0.5 cores");
  });
});
