import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { sandboxesApi } from "@/lib/api/sandboxes";
import { useMutationsStore } from "@/lib/stores/mutations-store";
import type { AcceptedMutation, Sandbox } from "@/types/api";
import { SandboxSnapshotsCard } from "./sandbox-snapshots-card";

const push = vi.hoisted(() => vi.fn());
vi.mock("next/navigation", () => ({ useRouter: () => ({ push }) }));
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

  it("forks several copies in one request and watches each of them", async () => {
    const accepted = (n: number) =>
      ({
        mutationId: `m-${n}`,
        targetGeneration: 1,
        resource: { id: `f-${n}`, name: `try-${n}` },
      }) as AcceptedMutation<Sandbox>;
    const fork = vi
      .spyOn(sandboxesApi, "forkSnapshot")
      .mockResolvedValue([accepted(1), accepted(2)]);
    const watch = vi.spyOn(useMutationsStore.getState(), "watch");
    render(<SandboxSnapshotsCard sandbox={{ id: "sb-1", name: "ci" } as Sandbox} />);

    fireEvent.click(screen.getAllByRole("button", { name: "Fork" })[0]);
    fireEvent.change(screen.getByLabelText("Sandbox name"), { target: { value: "try" } });
    fireEvent.change(screen.getByLabelText("Copies"), { target: { value: "33" } });
    expect(screen.getByRole("button", { name: "Fork Sandbox" })).toBeDisabled();
    fireEvent.change(screen.getByLabelText("Copies"), { target: { value: "2" } });
    fireEvent.change(screen.getByLabelText("Environment (optional)"), {
      target: { value: "TASK=parser=fast\n" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Fork 2 Sandboxes" }));

    await waitFor(() => expect(push).toHaveBeenCalledWith("/sandboxes"));
    expect(fork).toHaveBeenCalledWith(
      "sb-1",
      "s-1",
      { count: 2, name: "try", env: { TASK: "parser=fast" } },
      expect.any(String)
    );
    expect(watch.mock.calls.map(([entry]) => entry.resourceName)).toEqual(["try-1", "try-2"]);
  });

  it("keeps the default fork name whole and short enough", () => {
    render(<SandboxSnapshotsCard sandbox={{ id: "sb-1", name: `${"a".repeat(122)}🧪b` } as Sandbox} />);

    fireEvent.click(screen.getAllByRole("button", { name: "Fork" })[0]);
    expect(screen.getByLabelText("Sandbox name")).toHaveValue(`${"a".repeat(122)}🧪-fork`);
  });
});
