import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { networksApi } from "@/lib/api/networks";
import type { Network } from "@/types/api";
import { NetworkTable } from "./network-table";

const state = vi.hoisted(() => ({ permissions: {} as Record<string, boolean> }));
const confirmAction = vi.hoisted(() => vi.fn());

vi.mock("@/lib/hooks/use-permissions", () => ({
  usePermissions: () => ({ permissions: state.permissions, isLoading: false }),
}));
vi.mock("@/providers/confirmation-provider", () => ({ confirmAction }));

const network: Network = {
  id: "network-1",
  name: "web",
  subnet: "10.20.0.0/24",
  projectId: "project-1",
  attachedInterfaceCount: 1,
  dhcpEnabled: true,
  dnsServers: [],
  metadataEnabled: true,
  resolverEnabled: true,
  privateObjectStorage: false,
  externalAccess: true,
  uplinkAddress: "203.0.113.17",
  siteId: "site-1",
  conditions: { converged: true, targetGeneration: 1, observedGeneration: 1 },
};

describe("announcing a network", () => {
  beforeEach(() => {
    state.permissions = { "announce:network-1": true, "announceAt:network-1": true };
    confirmAction.mockResolvedValue(true);
    vi.spyOn(networksApi, "setAnnounced").mockResolvedValue(network);
  });

  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("turns it on and off after a confirmation", async () => {
    const onRefresh = vi.fn();
    const { rerender } = render(<NetworkTable networks={[network]} onRefresh={onRefresh} />);
    expect(screen.queryByText("Announced")).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Announce web" }));
    await waitFor(() => expect(networksApi.setAnnounced).toHaveBeenCalledWith("network-1", true));
    await waitFor(() => expect(onRefresh).toHaveBeenCalled());

    rerender(
      <NetworkTable networks={[{ ...network, announcement: "routes" }]} onRefresh={onRefresh} />
    );
    expect(screen.getByText("Announced")).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Stop announcing web" }));
    await waitFor(() =>
      expect(networksApi.setAnnounced).toHaveBeenLastCalledWith("network-1", false)
    );
  });

  it("changes nothing without the confirmation", async () => {
    confirmAction.mockResolvedValue(false);
    render(<NetworkTable networks={[network]} />);
    fireEvent.click(screen.getByRole("button", { name: "Announce web" }));
    await waitFor(() => expect(confirmAction).toHaveBeenCalled());
    expect(networksApi.setAnnounced).not.toHaveBeenCalled();
  });

  it("is offered only with the permission and an uplink address", () => {
    const { rerender } = render(
      <NetworkTable networks={[{ ...network, uplinkAddress: undefined }]} />
    );
    expect(screen.queryByRole("button", { name: "Announce web" })).toBeNull();
    // The project alone can't allow it: the site has to as well.
    for (const only of ["announce:network-1", "announceAt:network-1"]) {
      state.permissions = { [only]: true };
      rerender(<NetworkTable networks={[{ ...network }]} />);
      expect(screen.queryByRole("button", { name: "Announce web" })).toBeNull();
    }
  });
});
