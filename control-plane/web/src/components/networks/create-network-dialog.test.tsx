import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { networksApi } from "@/lib/api/networks";
import { CreateNetworkDialog } from "./create-network-dialog";

const site = vi.hoisted(() => ({ hasIPv6Uplink: true as boolean | undefined }));

vi.mock("@/lib/hooks/use-sites", () => ({
  useSites: () => ({ data: [{ id: "site-1", name: "home", ...site }], isLoading: false }),
}));
vi.mock("@/providers", () => ({
  useProjectContext: () => ({ currentProject: { id: "project-1", name: "Web" } }),
  NO_PROJECT_DESCRIPTION: "",
}));
vi.mock("@/components/metadata", () => ({
  MetadataFields: () => null,
  projectNode: () => null,
  useMetadataDraft: () => ({ changes: () => ({}), reset: () => {} }),
}));

const noInternet = "This site has no IPv6 uplink, so guests can't reach the internet without an IPv4 subnet.";
const open = () => {
  render(<CreateNetworkDialog open onOpenChange={vi.fn()} />);
  fireEvent.change(screen.getByLabelText("Name"), { target: { value: "app" } });
};
const create = () => fireEvent.click(screen.getByRole("button", { name: "Create Network" }));
const addressing = async () => {
  await waitFor(() => expect(networksApi.create).toHaveBeenCalled());
  const { subnet, gateway, subnet6, ipv6Enabled } = vi.mocked(networksApi.create).mock.calls[0][0];
  return { subnet, gateway, subnet6, ipv6Enabled };
};

describe("CreateNetworkDialog", () => {
  beforeEach(() => {
    site.hasIPv6Uplink = true;
    vi.spyOn(networksApi, "create").mockResolvedValue({} as never);
  });
  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("asks for a network with only a generated IPv6 subnet by default", async () => {
    open();
    expect(screen.getByLabelText("IPv4 subnet (CIDR)")).toBeDisabled();
    create();
    expect(await addressing()).toEqual({});
  });

  it("takes the person's own IPv6 subnet, which has to be a /64", async () => {
    open();
    fireEvent.change(screen.getByLabelText("IPv6 subnet"), { target: { value: "fd12:3456::/48" } });
    create();
    expect(networksApi.create).not.toHaveBeenCalled();
    fireEvent.change(screen.getByLabelText("IPv6 subnet"), { target: { value: "fd12:3456:789a::/64" } });
    create();
    expect(await addressing()).toEqual({ subnet6: "fd12:3456:789a::/64" });
  });

  it("adds an IPv4 subnet, and none once it is turned off again", async () => {
    open();
    fireEvent.click(screen.getByLabelText("IPv4 subnet"));
    create();
    expect(networksApi.create).not.toHaveBeenCalled();
    fireEvent.change(screen.getByLabelText("IPv4 subnet (CIDR)"), { target: { value: "10.0.0.0/24" } });
    fireEvent.change(screen.getByLabelText("IPv4 gateway (optional)"), { target: { value: "10.0.0.9" } });
    create();
    expect(await addressing()).toEqual({ subnet: "10.0.0.0/24", gateway: "10.0.0.9" });

    vi.mocked(networksApi.create).mockClear();
    fireEvent.change(screen.getByLabelText("Name"), { target: { value: "app" } });
    create();
    expect(await addressing()).toEqual({});
  });

  it("warns while guests would have no way to the internet", () => {
    site.hasIPv6Uplink = false;
    open();
    expect(screen.getByText(noInternet)).toBeInTheDocument();
    fireEvent.click(screen.getByLabelText("IPv4 subnet"));
    expect(screen.queryByText(noInternet)).toBeNull();
    cleanup();

    site.hasIPv6Uplink = undefined;
    open();
    expect(screen.queryByText(noInternet)).toBeNull();
  });
});
