import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { loadBalancersApi, type LoadBalancer } from "@/lib/api/platform-services";
import type { VM } from "@/types/api";
import { LoadBalancerTargetsDialog } from "./load-balancer-targets-dialog";

const mutate = vi.hoisted(() => vi.fn((work: () => unknown) => work()));
vi.mock("@/lib/hooks", () => ({
  usePermissions: () => ({ permissions: { update: true } }),
  useWorkMutation: () => ({ mutate, isPending: false }),
}));

const loadBalancer = {
  id: "lb-1",
  name: "web",
  vip: "10.0.0.2",
  protocol: "tcp",
  healthCheck: { enabled: false },
  listeners: [{ id: "listener-1", port: 443, backendPort: 8443 }],
  backends: [],
} as unknown as LoadBalancer;

const nic = (orderIndex: number, family: "ipv4" | "ipv6", address: string) => ({
  orderIndex,
  deviceName: `net${orderIndex}`,
  addresses: [{ family, address }],
});
const vms = [
  {
    id: "vm-1",
    name: "app",
    networkInterfaces: [nic(0, "ipv6", "fd00::5"), nic(1, "ipv4", "10.0.0.5")],
  },
  { id: "vm-2", name: "v6-only", networkInterfaces: [nic(0, "ipv6", "fd00::6")] },
] as unknown as VM[];

const button = (name: string) =>
  screen.getByRole<HTMLButtonElement>("button", { name });

describe("LoadBalancerTargetsDialog", () => {
  beforeEach(() => {
    vi.spyOn(loadBalancersApi, "addBackend").mockResolvedValue({} as never);
    vi.spyOn(loadBalancersApi, "updateListener").mockResolvedValue({} as never);
    render(
      <LoadBalancerTargetsDialog
        loadBalancer={loadBalancer}
        vms={vms}
        onClose={vi.fn()}
        onChanged={vi.fn()}
      />
    );
  });
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("offers only a VM's IPv4 interfaces and picks the first one", async () => {
    fireEvent.change(screen.getByLabelText("Backend"), {
      target: { value: "vm-1" },
    });

    expect(screen.getByRole("option", { name: "net1 (10.0.0.5)" })).toBeInTheDocument();
    expect(screen.queryByRole("option", { name: /net0/ })).not.toBeInTheDocument();

    fireEvent.click(button("Add Backend"));
    await waitFor(() =>
      expect(loadBalancersApi.addBackend).toHaveBeenCalledWith("lb-1", {
        vmId: "vm-1",
        nicIndex: 1,
      })
    );
  });

  it("can't add a VM without an IPv4 interface", () => {
    fireEvent.change(screen.getByLabelText("Backend"), {
      target: { value: "vm-2" },
    });

    expect(screen.getByRole("option", { name: "No IPv4 interface" })).toBeInTheDocument();
    expect(button("Add Backend").disabled).toBe(true);
  });

  it("adds a backend by IP address", async () => {
    fireEvent.change(screen.getByLabelText("Backend"), { target: { value: "ip" } });
    fireEvent.change(screen.getByLabelText("IPv4 address"), {
      target: { value: " 192.0.2.7 " },
    });
    fireEvent.click(button("Add Backend"));

    await waitFor(() =>
      expect(loadBalancersApi.addBackend).toHaveBeenCalledWith("lb-1", {
        ipAddress: "192.0.2.7",
      })
    );
  });

  it("edits a listener in place", async () => {
    fireEvent.click(button("Edit listener on port 443"));
    fireEvent.change(screen.getByLabelText("Backend port"), {
      target: { value: "9443" },
    });
    fireEvent.click(button("Save Listener"));

    await waitFor(() =>
      expect(loadBalancersApi.updateListener).toHaveBeenCalledWith(
        "lb-1",
        "listener-1",
        443,
        9443
      )
    );
  });
});
