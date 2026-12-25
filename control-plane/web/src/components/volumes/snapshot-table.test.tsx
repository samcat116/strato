import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { VolumeSnapshot } from "@/types/api";
import { SnapshotTable } from "./snapshot-table";

const { deleteSnapshot, exportSnapshot, restoreSnapshot, permissions } = vi.hoisted(() => ({
  deleteSnapshot: vi.fn(),
  exportSnapshot: vi.fn(),
  restoreSnapshot: vi.fn(),
  permissions: { "delete:s-1": true, "delete:s-2": true } as Record<string, boolean>,
}));

vi.mock("@/lib/api/volumes", () => ({ volumesApi: { deleteSnapshot, exportSnapshot, restoreSnapshot } }));
vi.mock("@/lib/hooks/use-permissions", () => ({
  usePermissions: () => ({ permissions }),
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

  it("restores the volume from an available snapshot for people who may overwrite the volume", async () => {
    restoreSnapshot.mockReturnValue(new Promise(() => {}));
    const rows = [snapshots[0], { ...snapshots[1], status: "creating" } as VolumeSnapshot];
    const { rerender } = render(<SnapshotTable snapshots={rows} volumes={[]} />);
    expect(screen.queryByRole("button", { name: "Restore nightly-1" })).toBeNull();

    permissions["restore:v-1"] = true;
    rerender(<SnapshotTable snapshots={[...rows]} volumes={[]} />);
    expect(screen.getByRole<HTMLButtonElement>("button", { name: "Restore nightly-2" }).disabled).toBe(true);
    fireEvent.click(screen.getByRole("button", { name: "Restore nightly-1" }));
    await waitFor(() =>
      expect(restoreSnapshot).toHaveBeenCalledWith("v-1", "s-1", expect.any(String))
    );
  });

  it("offers an export until the copy exists, and again after it failed", async () => {
    exportSnapshot.mockReturnValue(new Promise(() => {}));
    permissions["export:v-1"] = true;
    const withExport = (fields: Partial<VolumeSnapshot>) =>
      [{ ...snapshots[0], ...fields } as VolumeSnapshot];
    const { rerender } = render(<SnapshotTable snapshots={withExport({})} volumes={[]} />);
    const button = () => screen.queryByRole<HTMLButtonElement>("button", { name: "Export nightly-1" });
    expect(button()?.disabled).toBe(false);

    rerender(<SnapshotTable snapshots={withExport({ exportDesired: true })} volumes={[]} />);
    expect(button()?.disabled).toBe(true);
    expect(screen.getByText("Exporting…")).toBeTruthy();

    const exportedAt = "2026-12-25T00:00:00Z";
    rerender(<SnapshotTable snapshots={withExport({ exportDesired: true, exportedAt })} volumes={[]} />);
    expect(button()).toBeNull();
    expect(screen.getByText("In object storage")).toBeTruthy();

    const conditions = { degraded: { reason: "disk full" } } as unknown as VolumeSnapshot["conditions"];
    rerender(<SnapshotTable snapshots={withExport({ exportDesired: true, conditions })} volumes={[]} />);
    expect(screen.getByText("Export failed")).toBeTruthy();
    fireEvent.click(button()!);
    await waitFor(() => expect(exportSnapshot).toHaveBeenCalledWith("v-1", "s-1", expect.any(String)));
  });
});
