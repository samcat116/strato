import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { sitesApi } from "@/lib/api/sites";
import type { Site, SiteUplink } from "@/types/api";
import { UplinkDialog } from "./uplink-dialog";

const host = (agentId: string, isGatewayHost = true) => ({
  agentId,
  name: `host-${agentId}`,
  isGatewayHost,
  isSupported: true,
  canCarryTraffic: agentId !== "down",
});

function open(current: SiteUplink, onClose = () => {}, client = new QueryClient()) {
  vi.spyOn(sitesApi, "getUplink").mockResolvedValue(current);
  const update = vi.spyOn(sitesApi, "updateUplink").mockResolvedValue(current);
  render(
    <QueryClientProvider client={client}>
      <UplinkDialog site={{ id: "s1", name: "Lab" } as Site} onClose={onClose} />
    </QueryClientProvider>
  );
  return update;
}
const site = (current: Partial<SiteUplink>): SiteUplink => ({
  staticRoutes: [],
  hosts: [host("a")],
  projectGateways: [],
  warnings: [],
  ...current,
});
const field = (label: string) => screen.getByLabelText<HTMLInputElement>(label);
const save = () => screen.getByRole<HTMLButtonElement>("button", { name: "Save" });

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe("UplinkDialog", () => {
  it("sets a gateway and lets every host carry traffic by default", async () => {
    const update = open(site({ hosts: [host("a"), host("b")] }));
    await waitFor(() => expect(field("IPv4 gateway").disabled).toBe(false));
    expect(save().disabled).toBe(true);
    fireEvent.change(field("IPv4 gateway"), { target: { value: " 192.0.2.1/24 " } });
    fireEvent.click(save());
    await waitFor(() =>
      expect(update).toHaveBeenCalledWith("s1", { type: "lan", gateway: "192.0.2.1/24" })
    );
  });

  it("reads upstream NAT64 and clears its prefix when switching to gateway hosts", async () => {
    const update = open(site({
      type: "lan", gateway: "192.0.2.1/24", gateway6: "2001:db8::1/64",
      nat64: "network", nat64Prefix: "2001:db8:64::/96",
    }));
    await screen.findByDisplayValue("2001:db8:64::/96");
    fireEvent.change(field("NAT64"), { target: { value: "gateway" } });
    expect(screen.queryByLabelText("NAT64 prefix")).toBeNull();
    fireEvent.click(save());
    await waitFor(() => expect(update).toHaveBeenCalledWith("s1", {
      type: "lan", gateway: "192.0.2.1/24", gateway6: "2001:db8::1/64", nat64: "gateway",
    }));
  });

  it("updates the site in cached lists without invalidating unrelated sites", async () => {
    const client = new QueryClient();
    const list = ["sites", { orgId: null }];
    const other = ["sites", "s2", "uplink"];
    client.setQueryData(list, [{ id: "s1", nat64: "off" }, { id: "s2", nat64: "network" }]);
    client.setQueryData(other, site({}));
    const current = site({ type: "lan", gateway: "192.0.2.1/24", nat64: "off" });
    const update = open(current, () => {}, client);
    update.mockResolvedValue({ ...current, nat64: "gateway" });
    await screen.findByDisplayValue("192.0.2.1/24");
    fireEvent.change(field("NAT64"), { target: { value: "gateway" } });
    fireEvent.click(save());
    await waitFor(() => expect(update).toHaveBeenCalled());
    await waitFor(() => expect(client.getQueryData(list)).toEqual([
      { id: "s1", nat64: "gateway" }, { id: "s2", nat64: "network" },
    ]));
    expect(client.getQueryState(list)?.isInvalidated).toBe(false);
    expect(client.getQueryState(other)?.isInvalidated).toBe(false);
  });

  it("limits the gateway hosts, and needs at least one", async () => {
    const update = open({
      staticRoutes: [],
      type: "lan",
      gateway: "192.0.2.1/24",
      gateway6: "2001:db8::1/64",
      // The second choice has left the site.
      gatewayHostIds: ["a", "gone"],
      hosts: [host("a"), host("b", false)],
      projectGateways: [],
      warnings: ["Update host-b."],
    });
    await screen.findByText("Update host-b.");
    fireEvent.click(screen.getByLabelText("host-a"));
    expect(save().disabled).toBe(true);
    fireEvent.click(screen.getByLabelText("host-b"));
    fireEvent.click(save());
    await waitFor(() =>
      expect(update).toHaveBeenCalledWith("s1", {
        type: "lan",
        gateway: "192.0.2.1/24",
        gateway6: "2001:db8::1/64",
        gatewayHostIds: ["b"],
      })
    );
  });

  it("shows each project's gateway and the hosts that can't be one now", async () => {
    open({
      staticRoutes: [],
      type: "lan",
      gateway: "192.0.2.1/24",
      gatewayHostIds: ["a", "down"],
      hosts: [host("a"), host("down")],
      projectGateways: [
        { projectId: "p1", projectName: "Shop", agentId: "a", hostName: "host-a" },
        { projectId: "p2", projectName: "Wiki" },
      ],
      warnings: [],
    });
    const gateways = await screen.findByRole("region", { name: "Current gateways" });
    expect([...gateways.querySelectorAll("dl > div")].map((row) => row.textContent)).toEqual([
      "Shophost-a",
      "WikiNone",
    ]);
    expect(screen.getAllByText("Can't carry traffic right now")).toHaveLength(1);
  });

  it("asks for the AS number at a BGP site only", async () => {
    const update = open(site({ type: "lan", gateway: "192.0.2.1/24" }));
    await waitFor(() => expect(field("Type").disabled).toBe(false));
    expect(screen.queryByLabelText("AS number")).toBeNull();
    fireEvent.change(field("Type"), { target: { value: "bgp" } });
    fireEvent.change(field("AS number"), { target: { value: "AS64512" } });
    expect(save().disabled).toBe(true);
    fireEvent.change(field("AS number"), { target: { value: " 4200000001 " } });
    fireEvent.click(save());
    await waitFor(() =>
      expect(update).toHaveBeenCalledWith("s1", {
        type: "bgp",
        gateway: "192.0.2.1/24",
        asNumber: 4200000001,
      })
    );
  });

  it("removes the settings when the gateways are emptied", async () => {
    const update = open(site({ type: "lan", gateway: "192.0.2.1/24" }));
    await waitFor(() => expect(field("IPv4 gateway").value).toBe("192.0.2.1/24"));
    fireEvent.change(field("IPv4 gateway"), { target: { value: "" } });
    fireEvent.click(save());
    await waitFor(() => expect(update).toHaveBeenCalledWith("s1", {}));
  });

  it("sets up peered hosts and stays open to show the new static routes", async () => {
    const onClose = vi.fn();
    const update = open(site({ type: "lan", gateway: "192.0.2.1/24" }), onClose);
    await waitFor(() => expect(field("Type").disabled).toBe(false));
    expect(screen.queryByLabelText("Shared IPv4 address")).toBeNull();
    fireEvent.change(field("Type"), { target: { value: "peered" } });
    fireEvent.change(field("IPv4 gateway"), { target: { value: "203.0.113.1/24" } });
    fireEvent.change(field("IPv6 gateway (optional)"), { target: { value: "2001:db8:1::1/64" } });
    fireEvent.change(field("Shared IPv4 address"), { target: { value: "192.168.50.10 " } });
    // IPv6 needs its own shared address.
    expect(save().disabled).toBe(true);
    fireEvent.change(field("Shared IPv6 address"), { target: { value: "2001:db8:50::10" } });

    const saved = site({
      type: "peered",
      gateway: "203.0.113.1/24",
      gateway6: "2001:db8:1::1/64",
      sharedAddress: "192.168.50.10",
      sharedAddress6: "2001:db8:50::10",
      staticRoutes: [
        { destination: "203.0.113.0/24", nextHop: "192.168.50.10" },
        { destination: "2001:db8:1::/64", nextHop: "2001:db8:50::10" },
      ],
    });
    update.mockResolvedValue(saved);
    vi.mocked(sitesApi.getUplink).mockResolvedValue(saved);
    fireEvent.click(save());
    const routes = await screen.findByText(/^203\.0\.113\.0\/24 via/);
    expect(routes.textContent).toBe(
      "203.0.113.0/24 via 192.168.50.10\n2001:db8:1::/64 via 2001:db8:50::10"
    );
    expect(update).toHaveBeenCalledWith("s1", {
      type: "peered",
      gateway: "203.0.113.1/24",
      gateway6: "2001:db8:1::1/64",
      sharedAddress: "192.168.50.10",
      sharedAddress6: "2001:db8:50::10",
    });
    await waitFor(() => expect(field("Type").disabled).toBe(false));
    expect(save().disabled).toBe(true);
    expect(onClose).not.toHaveBeenCalled();

    // The routes didn't change, so there is nothing more to show.
    fireEvent.click(screen.getByLabelText("Allow every host"));
    fireEvent.click(save());
    await waitFor(() => expect(onClose).toHaveBeenCalled());
  });
});
