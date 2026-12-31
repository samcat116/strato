import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { CreateVolumeDialog } from "./create-volume-dialog";

const { create, snapshots } = vi.hoisted(() => {
  const snapshot = { status: "available", size: 20.5 * 1024 ** 3, sizeFormatted: "20.5 GiB" };
  return {
    create: vi.fn(),
    snapshots: [
      { ...snapshot, id: "s-1", name: "kept", exportedAt: "2026-12-25T00:00:00Z", labels: { team: "web" } },
      { ...snapshot, id: "s-2", name: "not-exported" },
    ],
  };
});

vi.mock("@/lib/hooks/use-permissions", () => ({ usePermissions: () => ({ permissions: { label: true } }) }));
vi.mock("@/lib/hooks/use-label-keys", () => ({
  useLabelKeys: () => [],
  useOwnLabels: () => ({ isLoading: false, isError: false }),
}));
vi.mock("@/lib/api/volumes", () => ({ volumesApi: { create } }));
vi.mock("@/lib/hooks", () => ({ useProjectStoragePools: () => ({ data: [], isLoading: false, error: null }) }));
vi.mock("@/lib/hooks/use-images", () => ({ useImages: () => ({ data: [], isLoading: false }) }));
vi.mock("@/lib/hooks/use-volumes", () => ({ useProjectVolumeSnapshots: () => ({ data: snapshots }) }));
vi.mock("@/providers", () => ({
  useProjectContext: () => ({ currentProject: { id: "p-1", name: "Demo", environments: ["default"] } }),
  NO_PROJECT_DESCRIPTION: "",
}));

beforeEach(() => {
  create.mockReset().mockReturnValue(new Promise(() => {}));
});
afterEach(cleanup);

it("creates a volume from a snapshot in object storage, at least as large as it", async () => {
  render(<CreateVolumeDialog open onOpenChange={() => {}} />);
  expect(screen.queryByRole("option", { name: /not-exported/ })).toBeNull();

  fireEvent.change(screen.getByLabelText("Name"), { target: { value: "copy" } });
  fireEvent.change(screen.getByLabelText("Source (optional)"), { target: { value: "snapshot:s-1" } });
  fireEvent.click(screen.getByRole("button", { name: "Create Volume" }));

  await waitFor(() => expect(create).toHaveBeenCalledTimes(1));
  expect(create.mock.calls[0][0]).toMatchObject({ sourceSnapshotId: "s-1", sourceImageId: undefined, sizeGB: 21 });
  // The server copies them; sending any takes the permission to label.
  expect(create.mock.calls[0][0]).not.toHaveProperty("labels");
});

it("can leave out a label that the snapshot would pass on", async () => {
  render(<CreateVolumeDialog open onOpenChange={() => {}} />);
  fireEvent.change(screen.getByLabelText("Name"), { target: { value: "copy" } });
  fireEvent.change(screen.getByLabelText("Source (optional)"), { target: { value: "snapshot:s-1" } });
  expect(screen.getByLabelText("Label 1 key")).toHaveValue("team");
  fireEvent.click(screen.getByRole("button", { name: "Remove label 1" }));
  fireEvent.click(screen.getByRole("button", { name: "Create Volume" }));

  await waitFor(() => expect(create).toHaveBeenCalledTimes(1));
  expect(create.mock.calls[0][0]).toMatchObject({ labels: {} });
});
