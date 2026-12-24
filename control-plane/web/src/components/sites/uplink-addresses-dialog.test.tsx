import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { sitesApi } from "@/lib/api/sites";
import type { Site, SiteUplinkAddresses } from "@/types/api";
import { UplinkAddressesDialog } from "./uplink-addresses-dialog";

function open(current: SiteUplinkAddresses) {
  vi.spyOn(sitesApi, "getUplinkAddresses").mockResolvedValue(current);
  const update = vi.spyOn(sitesApi, "updateUplinkAddresses").mockResolvedValue(current);
  const onClose = vi.fn();
  render(
    <QueryClientProvider client={new QueryClient()}>
      <UplinkAddressesDialog site={{ id: "s1", name: "Lab" } as Site} onClose={onClose} />
    </QueryClientProvider>
  );
  return { update, onClose };
}
const field = (label: string) => screen.getByLabelText<HTMLInputElement>(label);
const save = () => screen.getByRole<HTMLButtonElement>("button", { name: "Save" });

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe("UplinkAddressesDialog", () => {
  it("shows the assigned addresses and keeps the range that was not edited", async () => {
    const { update, onClose } = open({
      cidr: "192.0.2.16/28",
      cidr6: "2001:db8::40/122",
      addresses: [
        { projectId: "p1", projectName: "Shop", address: "192.0.2.17", address6: "2001:db8::41" },
      ],
    });
    await screen.findByText("192.0.2.17, 2001:db8::41");
    expect(save().disabled).toBe(true);

    fireEvent.change(field("IPv4 range"), { target: { value: " 192.0.2.0/27 " } });
    fireEvent.click(save());
    await waitFor(() => expect(onClose).toHaveBeenCalled());
    expect(update).toHaveBeenCalledWith("s1", {
      cidr: "192.0.2.0/27",
      cidr6: "2001:db8::40/122",
    });
  });

  it("moves projects that are on their own switch, and says why one stayed", async () => {
    const project = (projectId: string, uplinkSwitch: "own" | "moving" | "shared") => ({
      projectId,
      projectName: projectId,
      address: "192.0.2.17",
      uplinkSwitch,
    });
    open({
      cidr: "192.0.2.16/28",
      addresses: [
        project("Shop", "shared"),
        { ...project("Wiki", "own"), moveError: "Moved back: no answer from 192.0.2.40" },
      ],
    });
    const move = vi.spyOn(sitesApi, "moveToUplinkSwitch").mockResolvedValue({
      cidr: "192.0.2.16/28",
      addresses: [project("Shop", "shared"), project("Wiki", "moving")],
    });
    await screen.findByText("Moved back: no answer from 192.0.2.40");
    expect(screen.getAllByText("On its own switch")).toHaveLength(1);

    fireEvent.click(screen.getByRole("button", { name: "Move to shared switch" }));
    await screen.findByText("Moving to the shared switch…");
    expect(move).toHaveBeenCalledWith("s1");
    expect(screen.queryByRole("button", { name: "Move to shared switch" })).toBeNull();
  });

  it("removes a range by emptying it, and shows the server's warning", async () => {
    const { update } = open({
      cidr: "192.0.2.16/28",
      addresses: [],
      warning: "Projects share one address.",
    });
    await screen.findByText("Projects share one address.");
    fireEvent.change(field("IPv4 range"), { target: { value: "" } });
    fireEvent.click(save());
    await waitFor(() =>
      expect(update).toHaveBeenCalledWith("s1", { cidr: undefined, cidr6: undefined })
    );
  });
});
