import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { VMGuestOptionsFields } from "./create-vm-guest-options-fields";

function fields(isFirecracker = false, isAppleVirtualization = false) {
  const setGuestAgentEnabled = vi.fn();
  const setGuestIdentityEnabled = vi.fn();
  render(<VMGuestOptionsFields
    isLoading={false} isFirecracker={isFirecracker} isAppleVirtualization={isAppleVirtualization}
    metadataEnabled metadataSource="iso" metadataSourceForcedToISO={false}
    allSelectedNetworksDisableMetadata={false} guestAgentEnabled={false}
    setMetadataEnabled={vi.fn()} setMetadataSource={vi.fn()}
    setGuestAgentEnabled={setGuestAgentEnabled}
    guestIdentityEnabled={false} setGuestIdentityEnabled={setGuestIdentityEnabled}
    userData={"#!/bin/sh\necho tenant"} onUserDataChange={vi.fn()}
  />);
  return { setGuestAgentEnabled, setGuestIdentityEnabled };
}
describe("Guest-agent opt-in", () => {
  afterEach(cleanup);
  it("starts off, discloses root execution and recreation, and allows explicit opt-in", () => {
    const { setGuestAgentEnabled: change } = fields();
    const option = screen.getByRole("checkbox", { name: /Install Strato guest agent/ });
    expect(option).not.toBeChecked();
    expect(screen.getAllByText("Can't be changed after creation.")).toHaveLength(2);
    fireEvent.click(screen.getByRole("button", { name: /About Install Strato guest agent/ }));
    expect(screen.getByRole("tooltip")).toHaveTextContent(/run commands in this VM as root/);
    fireEvent.click(option);
    expect(change).toHaveBeenCalledWith(true);
    expect(screen.getByLabelText(/^Cloud-init user data/)).toHaveValue("#!/bin/sh\necho tenant");
  });
  it("does not offer installation for Firecracker", () => {
    fields(true);
    expect(screen.getByRole("checkbox", { name: /Install Strato guest agent/ })).toBeDisabled();
  });
  it("offers the identity daemon on its own, and only on QEMU", () => {
    const { setGuestAgentEnabled, setGuestIdentityEnabled } = fields();
    const option = screen.getByRole("checkbox", { name: /Install Strato identity daemon/ });
    expect(option).not.toBeChecked();
    fireEvent.click(option);
    expect(setGuestIdentityEnabled).toHaveBeenCalledWith(true);
    expect(setGuestAgentEnabled).not.toHaveBeenCalled();
    cleanup();
    fields(true);
    expect(screen.getByRole("checkbox", { name: /Install Strato identity daemon/ })).toBeDisabled();
  });
  it("keeps link-local metadata off for Apple while retaining ISO user data", () => {
    fields(false, true);
    const option = screen.getByRole("checkbox", { name: /Serve instance metadata/ });
    expect(option).toBeDisabled();
    expect(option).not.toBeChecked();
    expect(screen.getByText("Not available for Apple NAT guests.")).toBeInTheDocument();
    expect(screen.getByLabelText(/^Cloud-init user data/)).toHaveValue("#!/bin/sh\necho tenant");
  });

});
