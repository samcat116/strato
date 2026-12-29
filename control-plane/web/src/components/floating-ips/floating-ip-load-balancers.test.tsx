import { act, cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import {
  floatingIPsApi,
  type FloatingIP,
  type FloatingIPPool,
  type LoadBalancer,
} from "@/lib/api/platform-services";
import type { ActionCheckItem, Network, VM } from "@/types/api";
import { attachableLoadBalancers } from "./attachable-load-balancers";
import { AllocateFloatingIPDialog, AttachFloatingIPDialog } from "./floating-ip-dialogs";
import { FloatingIPTable } from "./floating-ip-table";

const denied = vi.hoisted(() => new Set<string>());
vi.mock("@/lib/hooks/use-permissions", () => ({ usePermissions: () => ({ permissions: {} }) }));
vi.mock("@/lib/hooks/use-label-keys", () => ({
  useLabelKeys: () => [],
  useOwnLabels: () => ({ isLoading: false, isError: false }),
}));
vi.mock("@/lib/hooks", () => ({
  usePermissions: (checks: ActionCheckItem[]) => ({
    permissions: Object.fromEntries(
      checks.map((check) => [check.key, !denied.has(check.node.id)])
    ),
  }),
}));

const address = {
  id: "fip-1",
  address: "203.0.113.5",
  poolId: "pool-1",
  projectId: "project-1",
} as FloatingIP;
const pools = [{ id: "pool-1", name: "public", siteId: "site-1" }] as FloatingIPPool[];
const loadBalancer = (id: string, logicalNetworkId = "net-1") =>
  ({ id, name: id, vip: "10.0.0.2", logicalNetworkId }) as LoadBalancer;
const vms = [
  {
    id: "vm-1",
    name: "app",
    networkInterfaces: [
      { id: "nic-1", deviceName: "net0", network: "front" },
      { id: "nic-2", deviceName: "net1", network: "back" },
    ],
  },
] as unknown as VM[];

const button = (name: string) =>
  screen.getByRole<HTMLButtonElement>("button", { name });

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  denied.clear();
});

describe("attachableLoadBalancers", () => {
  const networks = [
    { id: "net-1", siteId: "site-1", externalAccess: true },
    { id: "isolated", siteId: "site-1", externalAccess: false },
    { id: "elsewhere", siteId: "site-2", externalAccess: true },
  ] as Network[];

  it("leaves out what the server would refuse", () => {
    const result = attachableLoadBalancers(address, {
      loadBalancers: [
        loadBalancer("fits"),
        loadBalancer("taken"),
        loadBalancer("no-uplink", "isolated"),
        loadBalancer("other-site", "elsewhere"),
        loadBalancer("network-not-loaded", "unknown"),
      ],
      networks,
      pools,
      floatingIPs: [address, { ...address, id: "fip-2", loadBalancerId: "taken" }],
    });

    expect(result.map(({ id }) => id)).toEqual(["fits", "network-not-loaded"]);
  });
});

describe("AttachFloatingIPDialog", () => {
  beforeEach(() => {
    vi.spyOn(floatingIPsApi, "attach").mockResolvedValue(address);
  });

  const open = () =>
    render(
      <AttachFloatingIPDialog
        address={address}
        vms={vms}
        loadBalancers={[loadBalancer("lb-1"), loadBalancer("lb-2")]}
        onClose={vi.fn()}
        onSaved={vi.fn()}
      />
    );
  const choose = (label: string, value: string) =>
    fireEvent.change(screen.getByLabelText(label), { target: { value } });

  it("attaches to a load balancer", async () => {
    open();
    expect(button("Attach").disabled).toBe(true);
    choose("Attach to", "lb-1");
    expect(screen.queryByLabelText("Interface")).not.toBeInTheDocument();
    fireEvent.click(button("Attach"));

    await waitFor(() =>
      expect(floatingIPsApi.attach).toHaveBeenCalledWith("fip-1", {
        loadBalancerId: "lb-1",
      })
    );
  });

  it("drops the chosen interface when the target changes", async () => {
    open();
    choose("Attach to", "vm-1");
    choose("Interface", "nic-2");
    choose("Attach to", "lb-1");
    choose("Attach to", "vm-1");
    fireEvent.click(button("Attach"));

    await waitFor(() =>
      expect(floatingIPsApi.attach).toHaveBeenCalledWith("fip-1", { vmId: "vm-1" })
    );
  });

  it("offers only load balancers that the user may update", () => {
    denied.add("lb-2");
    open();

    expect(screen.getByRole("option", { name: /lb-1/ })).toBeInTheDocument();
    expect(screen.queryByRole("option", { name: /lb-2/ })).not.toBeInTheDocument();
  });
});

describe("FloatingIPTable", () => {
  it("shows the load balancer and offers to detach the address", () => {
    render(
      <FloatingIPTable
        floatingIPs={[{ ...address, loadBalancerId: "web" }]}
        pools={pools}
        vms={[]}
        loadBalancers={[loadBalancer("web")]}
        isLoading={false}
        onAttach={vi.fn()}
        onChanged={vi.fn()}
      />
    );

    expect(screen.getByRole("link", { name: "web" })).toHaveAttribute(
      "href",
      "/load-balancers"
    );
    expect(screen.getByText("10.0.0.2")).toBeInTheDocument();
    expect(button("Detach 203.0.113.5").disabled).toBe(false);
    expect(button("Release 203.0.113.5").disabled).toBe(true);
    expect(
      screen.queryByRole("button", { name: "Attach 203.0.113.5" })
    ).not.toBeInTheDocument();
  });
});

describe("AllocateFloatingIPDialog", () => {
  it("sends one key for a double click", async () => {
    const allocate = vi.spyOn(floatingIPsApi, "allocate").mockResolvedValue(address);
    const onSaved = vi.fn();
    render(
      <AllocateFloatingIPDialog
        pools={pools}
        projectId="project-1"
        projectName="Web"
        onClose={vi.fn()}
        onSaved={onSaved}
      />
    );
    const form = button("Allocate Floating IP").closest("form")!;
    act(() => {
      form.requestSubmit();
      form.requestSubmit();
    });
    await waitFor(() => expect(onSaved).toHaveBeenCalled());

    const keys = allocate.mock.calls.map((call) => call[1]);
    expect(keys[0]).toBeTruthy();
    expect(new Set(keys).size).toBe(1);
  });
});
