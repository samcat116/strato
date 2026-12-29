import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { networksApi } from "@/lib/api/networks";
import { dnsApi, type DNSRecord, type DNSZone } from "@/lib/api/platform-services";
import { DNSRecordFormDialog } from "./dns-record-form-dialog";
import { DNSZoneFormDialog } from "./dns-zone-form-dialog";
import { DNSZoneNetworksCard } from "./dns-zone-networks-card";
import { DNSZoneOutsideCard } from "./dns-zone-outside-card";

const mocks = vi.hoisted(() => ({
  mutate: vi.fn((work: () => unknown) => work()),
  networks: { data: [] as unknown[] | undefined, error: null as Error | null, refetch: vi.fn() },
  user: { isSystemAdmin: true },
  ownLabels: vi.fn(() => ({ isLoading: false, isError: false })),
}));
vi.mock("@/lib/hooks/use-permissions", () => ({ usePermissions: () => ({ permissions: {} }) }));
vi.mock("@/lib/hooks/use-label-keys", () => ({
  useLabelKeys: () => [],
  useOwnLabels: mocks.ownLabels,
}));
vi.mock("@/providers", () => ({ useAuth: () => ({ user: mocks.user }) }));
vi.mock("@/lib/hooks", () => ({
  useNetworks: () => mocks.networks,
  usePermissions: (checks: { key: string }[]) => ({
    permissions: Object.fromEntries(checks.map((check) => [check.key, true])),
  }),
  useWorkMutation: () => ({ mutate: mocks.mutate, isPending: false }),
}));
vi.mock("@/providers/confirmation-provider", () => ({
  confirmAction: () => Promise.resolve(true),
}));

const zone = {
  id: "zone-1",
  name: "acme.internal",
  description: "Shared",
  projectId: "project-1",
  recordCount: 1,
  inboundEnabled: false,
  networks: [
    { networkId: "net-1", networkName: "frontend", isPrimary: true },
    { networkId: "net-2", networkName: "backend", isPrimary: false },
  ],
} as unknown as DNSZone;

const click = (name: string) =>
  fireEvent.click(screen.getByRole("button", { name }));
const type = (label: string, value: string) =>
  fireEvent.change(screen.getByLabelText(label), { target: { value } });
const callbacks = () => ({ onClose: vi.fn(), onSaved: vi.fn() });

beforeEach(() => {
  mocks.networks.data = [];
  mocks.networks.error = null;
  mocks.user.isSystemAdmin = true;
  vi.spyOn(dnsApi, "setInbound").mockResolvedValue(zone);
  vi.spyOn(dnsApi, "updateZone").mockResolvedValue(zone);
  vi.spyOn(dnsApi, "attachNetwork").mockResolvedValue(zone);
  vi.spyOn(dnsApi, "createRecord").mockResolvedValue({} as DNSRecord);
  vi.spyOn(dnsApi, "updateRecord").mockResolvedValue({} as DNSRecord);
  vi.spyOn(networksApi, "update").mockResolvedValue({} as never);
});
afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe("DNSZoneFormDialog", () => {
  it("doesn't undo a rename made while only the description is edited", async () => {
    const view = render(
      <DNSZoneFormDialog zone={zone} projectId="project-1" {...callbacks()} />
    );
    // The detail page hands down refreshed data while the dialog is open.
    view.rerender(
      <DNSZoneFormDialog
        zone={{ ...zone, name: "renamed.internal" }}
        projectId="project-1"
        {...callbacks()}
      />
    );
    type("Description (optional)", "");
    click("Save Changes");

    await waitFor(() =>
      expect(dnsApi.updateZone).toHaveBeenCalledWith("zone-1", { description: "" })
    );
  });
});

describe("DNSZoneOutsideCard", () => {
  const outside = () =>
    screen.getByRole("switch", { name: "Resolve acme.internal from outside" });

  it("lets a system administrator turn the zone on and off", async () => {
    const onChanged = vi.fn();
    const view = render(<DNSZoneOutsideCard zone={zone} onChanged={onChanged} />);
    fireEvent.click(outside());
    await waitFor(() =>
      expect(dnsApi.setInbound).toHaveBeenCalledWith("zone-1", true)
    );
    await waitFor(() => expect(onChanged).toHaveBeenCalled());

    view.rerender(
      <DNSZoneOutsideCard
        zone={{ ...zone, inboundEnabled: true, inboundWarning: "No route to backend." }}
        onChanged={onChanged}
      />
    );
    expect(screen.getByText("No route to backend.")).toBeInTheDocument();
    await waitFor(() => expect(outside()).toBeEnabled());
    fireEvent.click(outside());
    await waitFor(() =>
      expect(dnsApi.setInbound).toHaveBeenLastCalledWith("zone-1", false)
    );
  });

  it("is read-only for everyone else", () => {
    mocks.user.isSystemAdmin = false;
    render(<DNSZoneOutsideCard zone={zone} onChanged={vi.fn()} />);
    expect(outside()).toBeDisabled();
    expect(
      screen.getByText(/A system administrator can change this\./)
    ).toBeInTheDocument();
  });
});

describe("DNSZoneNetworksCard", () => {
  it("promotes an attached network and clears a primary one", async () => {
    render(<DNSZoneNetworksCard zone={zone} onChanged={vi.fn()} />);

    click("Make this the primary zone of backend");
    await waitFor(() =>
      expect(dnsApi.attachNetwork).toHaveBeenCalledWith("zone-1", "net-2", true)
    );

    click("Stop using this as the primary zone of frontend");
    await waitFor(() =>
      expect(networksApi.update).toHaveBeenCalledWith("net-1", {
        clearPrimaryDnsZone: true,
        // So the server can refuse if the network has another primary by now.
        expectedPrimaryDnsZoneId: "zone-1",
      })
    );
    expect(
      screen.getByRole<HTMLButtonElement>("button", { name: "Detach frontend" })
        .disabled
    ).toBe(true);
  });

  it("says when the project's networks didn't load, and retries", () => {
    mocks.networks.data = undefined;
    mocks.networks.error = new Error("Gateway timeout");
    render(<DNSZoneNetworksCard zone={zone} onChanged={vi.fn()} />);

    expect(screen.getByRole("alert")).toHaveTextContent("Unable to load networks.");
    click("Try again");
    expect(mocks.networks.refetch).toHaveBeenCalled();
  });
});

describe("DNSRecordFormDialog", () => {
  it("creates a record at the zone itself when the name is left empty", async () => {
    render(<DNSRecordFormDialog zone={zone} {...callbacks()} />);
    type("Name", " ");
    type("Type", "TXT");
    type("Value", " v=spf1 -all ");
    click("Create Record");

    await waitFor(() =>
      expect(dnsApi.createRecord).toHaveBeenCalledWith("zone-1", {
        name: "@",
        type: "TXT",
        value: "v=spf1 -all",
        ttl: 300,
      })
    );
  });

  it("asks for the user's own labels in the zone, whose policies decide about records", () => {
    render(<DNSRecordFormDialog zone={zone} {...callbacks()} />);
    expect(mocks.ownLabels).toHaveBeenCalledWith("project-1", { type: "dns_zone", id: "zone-1" });
  });

  it("sends only what was edited, because a TTL is shared with other records", async () => {
    const record = {
      id: "record-1",
      name: "web",
      fqdn: "web.acme.internal",
      type: "A",
      value: "10.0.0.5",
      ttl: 60,
    } as DNSRecord;
    render(<DNSRecordFormDialog zone={zone} record={record} {...callbacks()} />);

    expect(screen.getByLabelText("Name")).toBeDisabled();
    expect(screen.getByLabelText("Type")).toBeDisabled();
    type("Value", "10.0.0.6");
    click("Save Changes");

    await waitFor(() =>
      expect(dnsApi.updateRecord).toHaveBeenCalledWith("zone-1", "record-1", {
        value: "10.0.0.6",
      })
    );
  });
});
