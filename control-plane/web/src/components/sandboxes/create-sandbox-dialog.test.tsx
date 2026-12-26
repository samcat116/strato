import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { CreateSandboxDialog } from "./create-sandbox-dialog";

const { create } = vi.hoisted(() => ({ create: vi.fn() }));

vi.mock("@/lib/api/sandboxes", () => ({ sandboxesApi: { create } }));
vi.mock("@/lib/hooks/use-accepted-mutation", () => ({
  useAcceptedMutation: () => ({
    isLoading: false,
    run: ({ request }: { request: (key: string) => unknown }) => request("key"),
  }),
}));
vi.mock("@/lib/hooks/use-networks", () => ({ useNetworks: () => ({ data: [] }) }));
vi.mock("@/lib/hooks/use-security-groups", () => ({
  useSecurityGroups: () => ({ data: [], isError: false }),
}));
vi.mock("@/providers", () => ({
  NO_PROJECT_DESCRIPTION: "",
  useProjectContext: () => ({ currentProject: { id: "project-1" } }),
}));
vi.mock("@/components/ui/workload-resource-class-field", () => ({
  WorkloadResourceClassField: () => null,
}));

const GIB = 1024 ** 3;

describe("CreateSandboxDialog", () => {
  beforeEach(() => create.mockReset());
  afterEach(cleanup);

  it.each([
    { typed: undefined, gib: 10 },
    { typed: "40", gib: 40 },
  ])("sends a $gib GiB disk when the field holds $typed", async ({ typed, gib }) => {
    render(<CreateSandboxDialog open onOpenChange={vi.fn()} />);
    fireEvent.change(screen.getByLabelText("Name"), { target: { value: "ci" } });
    fireEvent.change(screen.getByLabelText(/Image/), { target: { value: "alpine:3" } });
    if (typed) {
      fireEvent.change(screen.getByLabelText("Disk (GiB)"), { target: { value: typed } });
    }
    fireEvent.click(screen.getByRole("button", { name: /^Create/ }));

    await waitFor(() =>
      expect(create).toHaveBeenCalledWith(expect.objectContaining({ disk: gib * GIB }), "key")
    );
  });
});
