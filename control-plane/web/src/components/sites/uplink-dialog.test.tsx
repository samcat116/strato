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

function open(current: SiteUplink) {
  vi.spyOn(sitesApi, "getUplink").mockResolvedValue(current);
  const update = vi.spyOn(sitesApi, "updateUplink").mockResolvedValue(current);
  render(
    <QueryClientProvider client={new QueryClient()}>
      <UplinkDialog site={{ id: "s1", name: "Lab" } as Site} onClose={() => {}} />
    </QueryClientProvider>
  );
  return update;
}
const field = (label: string) => screen.getByLabelText<HTMLInputElement>(label);
const save = () => screen.getByRole<HTMLButtonElement>("button", { name: "Save" });

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe("UplinkDialog", () => {
  it("sets a gateway and lets every host carry traffic by default", async () => {
    const update = open({ hosts: [host("a"), host("b")], projectGateways: [], warnings: [] });
    await waitFor(() => expect(field("IPv4 gateway").disabled).toBe(false));
    expect(save().disabled).toBe(true);
    fireEvent.change(field("IPv4 gateway"), { target: { value: " 192.0.2.1/24 " } });
    fireEvent.click(save());
    await waitFor(() =>
      expect(update).toHaveBeenCalledWith("s1", { type: "lan", gateway: "192.0.2.1/24" })
    );
  });

  it("limits the gateway hosts, and needs at least one", async () => {
    const update = open({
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

  it("removes the settings when the gateways are emptied", async () => {
    const update = open({ type: "lan", gateway: "192.0.2.1/24", hosts: [host("a")], projectGateways: [], warnings: [] });
    await waitFor(() => expect(field("IPv4 gateway").value).toBe("192.0.2.1/24"));
    fireEvent.change(field("IPv4 gateway"), { target: { value: "" } });
    fireEvent.click(save());
    await waitFor(() => expect(update).toHaveBeenCalledWith("s1", {}));
  });
});
