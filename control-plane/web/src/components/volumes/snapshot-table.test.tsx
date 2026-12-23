import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { VolumeSnapshot } from "@/types/api";
import { SnapshotTable } from "./snapshot-table";

const { deleteSnapshot } = vi.hoisted(() => ({ deleteSnapshot: vi.fn() }));

vi.mock("@/lib/api/volumes", () => ({ volumesApi: { deleteSnapshot } }));
vi.mock("@/lib/hooks/use-permissions", () => ({
  usePermissions: () => ({
    permissions: { "delete:s-1": true, "delete:s-2": true },
  }),
}));
vi.mock("@/providers/confirmation-provider", () => ({
  confirmAction: async () => true,
}));

const snapshots = ["1", "2"].map((n) => ({
  id: `s-${n}`,
  volumeId: "v-1",
  name: `nightly-${n}`,
  status: "available",
  sizeFormatted: "1 GB",
})) as unknown as VolumeSnapshot[];

afterEach(cleanup);

describe("SnapshotTable", () => {
  it("holds back other deletes until the first is accepted", async () => {
    let refuse: (error: Error) => void = () => {};
    deleteSnapshot.mockReturnValue(
      new Promise((_resolve, reject) => {
        refuse = reject;
      })
    );
    render(<SnapshotTable snapshots={snapshots} volumes={[]} />);
    const second = screen.getByRole<HTMLButtonElement>("button", {
      name: "Delete nightly-2",
    });
    expect(second.disabled).toBe(false);

    fireEvent.click(screen.getByRole("button", { name: "Delete nightly-1" }));
    await waitFor(() => expect(deleteSnapshot).toHaveBeenCalledTimes(1));
    expect(second.disabled).toBe(true);

    refuse(new Error("Refused"));
    await waitFor(() => expect(second.disabled).toBe(false));
  });
});
