import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { sandboxesApi } from "@/lib/api/sandboxes";
import type { Sandbox } from "@/types/api";
import { SandboxSnapshotsCard } from "./sandbox-snapshots-card";

vi.mock("next/navigation", () => ({ useRouter: () => ({ push: vi.fn() }) }));
vi.mock("@/providers", () => ({
  useProjectContext: () => ({ currentProject: null }),
}));
vi.mock("@/providers/confirmation-provider", () => ({
  confirmAction: () => Promise.resolve(true),
}));
vi.mock("@/lib/hooks", () => ({
  useSandboxSnapshots: () => ({
    data: [
      { id: "s-1", name: "before", status: "ready" },
      { id: "s-2", name: "after", status: "ready" },
    ],
  }),
}));
vi.mock("@/lib/hooks/use-permissions", () => ({
  usePermissions: (checks: { key: string }[]) => ({
    permissions: Object.fromEntries(checks.map((check) => [check.key, true])),
  }),
}));

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe("SandboxSnapshotsCard", () => {
  it("disables every snapshot's actions while one is being changed", async () => {
    vi.spyOn(sandboxesApi, "deleteSnapshot").mockReturnValue(new Promise(() => {}));
    render(<SandboxSnapshotsCard sandbox={{ id: "sb-1", name: "ci" } as Sandbox} />);

    fireEvent.click(screen.getByRole("button", { name: "Delete snapshot before" }));

    await waitFor(() =>
      expect(screen.getByRole("button", { name: "Delete snapshot after" })).toBeDisabled()
    );
    for (const restore of screen.getAllByRole("button", { name: "Restore" })) {
      expect(restore).toBeDisabled();
    }
  });
});
