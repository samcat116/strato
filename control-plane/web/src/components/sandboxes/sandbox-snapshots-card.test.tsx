import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { sandboxesApi } from "@/lib/api/sandboxes";
import { useMutationsStore } from "@/lib/stores/mutations-store";
import type { AcceptedMutation, Sandbox } from "@/types/api";
import { SandboxSnapshotsCard } from "./sandbox-snapshots-card";

const push = vi.hoisted(() => vi.fn());
vi.mock("@/lib/hooks/use-label-keys", () => ({
  useLabelKeys: () => [],
  useOwnLabels: () => ({ isLoading: false, isError: false }),
}));
vi.mock("@/providers", () => ({ useProjectContext: () => ({ projects: [{id:"dst", name:"Destination", environments:["qa"]}] }) }));
vi.mock("@/lib/hooks/use-networks", () => ({ useNetworks: () => ({}) }));
vi.mock("@/lib/hooks/use-security-groups", () => ({ useSecurityGroups: () => ({}) }));
vi.mock("@/components/ui/workload-resource-class-field", () => ({ WorkloadResourceClassField: () => null }));
vi.mock("next/navigation", () => ({ useRouter: () => ({ push }) }));
vi.mock("@/providers/confirmation-provider", () => ({
  confirmAction: () => Promise.resolve(true),
}));
vi.mock("@/lib/hooks", () => ({
  useSandboxSnapshots: () => ({
    data: [
      { id: "s-1", name: "before", status: "ready" },
      // Its host lost the local copy, but the exported one is still there.
      { id: "s-2", name: "after", status: "error", exportedAt: "2026-12-24T12:00:00Z" },
    ],
  }),
}));
const denied = vi.hoisted(() => new Set<string>());
vi.mock("@/lib/hooks/use-permissions", () => ({
  usePermissions: (checks: { key: string; action: string }[]) => ({
    permissions: Object.fromEntries(
      checks.map((check) => [check.key, !denied.has(check.action)])
    ),
  }),
}));

afterEach(() => {
  cleanup();
  denied.clear();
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

  it("sends per-copy overrides instead of a count, with the destination and idle budget", async () => {
    const fork=vi.spyOn(sandboxesApi,"forkSnapshot").mockReturnValue(new Promise(()=>{}));
    render(<SandboxSnapshotsCard sandbox={{id:"sb",name:"source",projectId:"source"} as Sandbox}/>);
    fireEvent.click(screen.getAllByRole("button",{name:"Fork"})[0]);
    fireEvent.change(screen.getByLabelText("Destination project"),{target:{value:"dst"}});
    fireEvent.change(screen.getByLabelText("Project environment"),{target:{value:"qa"}});
    fireEvent.change(screen.getByLabelText("Idle TTL (seconds)"),{target:{value:"500"}});
    fireEvent.change(screen.getByLabelText("Copies"),{target:{value:"2"}});
    fireEvent.change(screen.getByLabelText("Copy 2 name"),{target:{value:"other"}});
    fireEvent.change(screen.getByLabelText("Copy 2 variables"),{target:{value:"TAG=blue"}});
    fireEvent.click(screen.getByText("Fork 2 Sandboxes"));
    await waitFor(()=>expect(fork).toHaveBeenCalled());
    expect(fork.mock.calls[0][2]).toEqual({name:"source-fork",projectId:"dst",environment:"qa",ttlSeconds:500,forks:[{},{name:"other",env:{TAG:"blue"}}]});
  });

  it("can suspend the sandbox after the snapshot and limit how long it is kept", async () => {
    const create = vi
      .spyOn(sandboxesApi, "createSnapshot")
      .mockReturnValue(new Promise(() => {}));
    render(
      <SandboxSnapshotsCard
        sandbox={
          {
            id: "sb-1",
            name: "ci",
            status: "Running",
            hypervisorId: "a-1",
            conditions: { observedGeneration: 1 },
          } as Sandbox
        }
      />
    );

    fireEvent.click(screen.getByRole("button", { name: "Take Snapshot" }));
    fireEvent.change(screen.getByLabelText("After the snapshot"), { target: { value: "suspend" } });
    fireEvent.change(screen.getByLabelText("Keep for"), { target: { value: "0" } });
    fireEvent.click(screen.getByRole("button", { name: "Snapshot and Suspend" }));

    await waitFor(() =>
      expect(create).toHaveBeenCalledWith(
        "sb-1",
        { name: undefined, stop: true, suspend: true, ttlSeconds: 0 },
        expect.any(String)
      )
    );
  });

  it("offers downloads only for a snapshot that has been exported", async () => {
    const download = vi.spyOn(sandboxesApi, "downloadSnapshotArtifact").mockResolvedValue();
    render(<SandboxSnapshotsCard sandbox={{ id: "sb-1", name: "ci" } as Sandbox} />);

    const buttons = screen.getAllByRole("button", { name: "Download" });
    expect(buttons).toHaveLength(1);
    expect(buttons[0]).toBeEnabled();
    fireEvent.keyDown(buttons[0], { key: "Enter" });
    fireEvent.click(await screen.findByRole("menuitem", { name: "Root filesystem" }));
    await waitFor(() => expect(download).toHaveBeenCalledWith("sb-1", "s-2", "rootfs"));
  });

  it("hides exporting, downloading and forking from people who may not export", () => {
    denied.add("sandbox:export");
    render(<SandboxSnapshotsCard sandbox={{ id: "sb-1", name: "ci" } as Sandbox} />);

    for (const name of ["Export", "Download", "Fork"]) {
      expect(screen.queryByRole("button", { name })).not.toBeInTheDocument();
    }
    expect(screen.getAllByRole("button", { name: "Restore" })).toHaveLength(2);
  });

  it("keeps the default fork name whole and short enough", () => {
    render(<SandboxSnapshotsCard sandbox={{ id: "sb-1", name: `${"a".repeat(122)}🧪b` } as Sandbox} />);

    fireEvent.click(screen.getAllByRole("button", { name: "Fork" })[0]);
    expect(screen.getByLabelText("Sandbox name")).toHaveValue(`${"a".repeat(122)}🧪-fork`);
  });
});
