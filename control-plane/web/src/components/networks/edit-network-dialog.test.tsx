import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { networksApi } from "@/lib/api/networks";
import type { Network } from "@/types/api";
import { EditNetworkDialog } from "./edit-network-dialog";

const network = {
  id: "net-1",
  name: "app",
  subnet: "10.0.0.0/24",
  gateway: "10.0.0.1",
  dhcpEnabled: true,
  dnsServers: ["1.1.1.1", "8.8.8.8"],
  externalAccess: true,
  metadataEnabled: true,
  resolverEnabled: true,
  privateObjectStorage: false,
  resolverAddresses: ["169.254.1.0", "fd00:ec2:1::1"],
} as unknown as Network;

const save = () => fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));

describe("EditNetworkDialog", () => {
  beforeEach(() => {
    vi.spyOn(networksApi, "update").mockResolvedValue({} as never);
  });
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("turns external access off without resending the other settings", async () => {
    render(<EditNetworkDialog network={network} open onOpenChange={vi.fn()} />);
    fireEvent.click(screen.getByLabelText("External access"));
    save();

    await waitFor(() => expect(networksApi.update).toHaveBeenCalled());
    const [id, changes] = vi.mocked(networksApi.update).mock.calls[0];
    expect(id).toBe("net-1");
    expect(JSON.parse(JSON.stringify(changes))).toEqual({ externalAccess: false });
  });

  it("shows where the resolver answers only while it is on", () => {
    render(<EditNetworkDialog network={network} open onOpenChange={vi.fn()} />);
    expect(screen.getByText("169.254.1.0, fd00:ec2:1::1")).toBeInTheDocument();
    fireEvent.click(screen.getByLabelText("Built-in DNS resolver"));
    expect(screen.queryByText("169.254.1.0, fd00:ec2:1::1")).toBeNull();
  });

  it("turns private object storage on, and says that it needs the resolver", async () => {
    render(<EditNetworkDialog network={network} open onOpenChange={vi.fn()} />);
    fireEvent.click(screen.getByLabelText("Private object storage"));
    expect(screen.queryByText("Needs the built-in DNS resolver.")).toBeNull();
    fireEvent.click(screen.getByLabelText("Built-in DNS resolver"));
    expect(screen.getByText("Needs the built-in DNS resolver.")).toBeInTheDocument();
    fireEvent.click(screen.getByLabelText("Built-in DNS resolver"));
    save();

    await waitFor(() => expect(networksApi.update).toHaveBeenCalled());
    const [, changes] = vi.mocked(networksApi.update).mock.calls[0];
    expect(JSON.parse(JSON.stringify(changes))).toEqual({ privateObjectStorage: true });
  });

  it("clears a search domain with an empty string", async () => {
    render(
      <EditNetworkDialog
        network={{ ...network, domainName: "corp.example.com" }}
        open
        onOpenChange={vi.fn()}
      />
    );
    fireEvent.change(screen.getByLabelText("Search domain (optional)"), { target: { value: "" } });
    save();

    await waitFor(() => expect(networksApi.update).toHaveBeenCalledWith("net-1", { domainName: "", ipv6Enabled: undefined }));
  });
});
