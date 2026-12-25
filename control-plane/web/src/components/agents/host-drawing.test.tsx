import { cleanup, fireEvent, render, screen, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import type { Agent, HostNetworkPort, VM } from "@/types/api";
import { HostDrawing } from "./host-drawing";

const GIB = 1024 ** 3;

const vms = Array.from({ length: 11 }, (_, index) => ({
  id: `vm-${index}`, name: `web-${index}`, status: "Running", hypervisorId: "node-1",
  cpu: 2, memory: 4 * GIB,
})) as VM[];

vi.mock("@/lib/hooks", () => ({
  useVMs: () => ({ data: vms }),
  useSandboxes: () => ({ data: [] }),
}));

const ports: HostNetworkPort[] = [
  {
    name: "enp3s0", linkUp: false, addresses: ["192.0.2.21/24"], driver: "igc",
    carriesVmUplink: false, carriesTunnels: true, carriesDefaultRoute: true,
  },
  {
    name: "enp5s0f0", linkUp: true, speedMbps: 10_000, connector: "fibre", addresses: [], attachedTo: "br-ex",
    receivedBitsPerSecond: 640_000_000, sentBitsPerSecond: 0,
    carriesVmUplink: true, carriesTunnels: false, carriesDefaultRoute: false,
  },
];

const agent = (fields: Partial<Agent> = {}) =>
  ({
    id: "node-1", name: "Node 1",
    resources: {
      totalCPU: 32, availableCPU: 10, totalMemory: 64 * GIB, availableMemory: 16 * GIB,
      totalDisk: 1000 * GIB, availableDisk: 500 * GIB, physicalFreeDisk: 700 * GIB,
    },
    networkPorts: ports,
    ...fields,
  }) as Agent;

describe("HostDrawing", () => {
  afterEach(cleanup);

  it("describes the VM uplink, then the port that is picked", () => {
    render(<HostDrawing agent={agent()} />);
    expect(screen.getByText("None, it belongs to br-ex")).toBeVisible();
    expect(screen.getByText("640 Mb/s in, 0 b/s out")).toBeVisible();

    const list = within(screen.getByRole("list", { name: "Network ports" }));
    const port = list.getByRole("button", { name: "enp3s0, Host and tunnels, Link down" });
    fireEvent.click(port);

    expect(port).toHaveAttribute("aria-pressed", "true");
    expect(screen.getByText("192.0.2.21/24")).toBeVisible();
    expect(screen.getByText("Not measured yet")).toBeVisible();
  });

  it("colors the share of the VM that is picked", () => {
    const { container } = render(<HostDrawing agent={agent()} />);
    const highlighted = () => container.querySelectorAll("[data-highlight]").length;
    expect(highlighted()).toBe(0);

    const row = screen.getByRole("button", { name: "web-1, Running, 2 cores, 4 GiB" });
    fireEvent.click(row);
    // Two cores and four squares of 1 GiB.
    expect(highlighted()).toBe(6);
    expect(screen.getByRole("link", { name: "Open web-1" })).toHaveAttribute("href", "/vms/vm-1");

    fireEvent.click(row);
    expect(highlighted()).toBe(0);
  });

  it("shortens a long list", () => {
    render(<HostDrawing agent={agent()} />);
    expect(screen.queryByText("web-10")).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Show 2 More" }));
    expect(screen.getByText("web-10")).toBeVisible();
  });

  it("says why there are no ports", () => {
    const { rerender } = render(<HostDrawing agent={agent({ networkPorts: undefined })} />);
    expect(screen.getByText(/hasn't reported its network ports/)).toBeVisible();
    rerender(<HostDrawing agent={agent({ networkPorts: [] })} />);
    expect(screen.getByText(/found no network cards/)).toBeVisible();
  });
});
