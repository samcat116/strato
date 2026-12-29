import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { CreateGuardrailDialog } from "./create-guardrail-dialog";
import { EditGuardrailDialog } from "./edit-guardrail-dialog";
import type { Guardrail } from "./guardrail-match-fields";

const { create, update } = vi.hoisted(() => ({
  create: vi.fn(),
  update: vi.fn(),
}));

vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }));
vi.mock("@/providers", () => ({
  useOrganization: () => ({ currentOrg: { id: "o-1" } }),
  useProjectContext: () => ({
    currentProject: { environments: ["development", "production"] },
  }),
}));
vi.mock("@/lib/hooks", () => ({
  useUsers: () => ({
    data: [{ id: "u-1", username: "kim", displayName: "Kim" }],
    isError: false,
  }),
  useGroups: () => ({
    data: [{ id: "g-1", name: "Contractors" }],
    isError: false,
  }),
}));
vi.mock("@/lib/hooks/use-governance", () => ({
  useCreateGuardrail: () => ({ mutateAsync: create }),
  useUpdateGuardrail: () => ({ mutateAsync: update }),
}));

const guardrail = {
  id: "gr-1",
  name: "no-deletes",
  description: "Keep things",
  node: { type: "project", id: "p-1" },
  effect: "forbid",
  actions: ["vm:delete"],
  principalMatch: { kind: "group", id: "g-1" },
  resourceMatch: { kind: "any" },
  shape: "principal",
  authored: false,
  enabled: true,
} as Guardrail;

const fill = (label: string, value: string) =>
  fireEvent.change(screen.getByLabelText(label), { target: { value } });

async function saveEdit(value: Guardrail, edit: () => void) {
  update.mockResolvedValue(undefined);
  render(<EditGuardrailDialog guardrail={value} onOpenChange={vi.fn()} />);
  edit();
  fireEvent.click(screen.getByRole("button", { name: "Save Changes" }));
  await waitFor(() => expect(update).toHaveBeenCalled());
  return update.mock.calls[0][0].data;
}

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("guardrail dialogs", () => {
  it("creates a limit on one group in one environment", async () => {
    create.mockResolvedValue(undefined);
    render(
      <CreateGuardrailDialog
        projectId="p-1"
        projectName="Web"
        onOpenChange={vi.fn()}
      />
    );
    fill("Name", "contractors-out");
    fill("Applies To", "group");
    fill("Group", "g-1");
    fill("On", "environment");
    fill("Environment", "production");
    fireEvent.click(screen.getByRole("button", { name: "Create Guardrail" }));
    await waitFor(() => expect(create).toHaveBeenCalled());
    expect(create.mock.calls[0][0]).toMatchObject({
      name: "contractors-out",
      actions: [],
      principalMatch: { kind: "group", id: "g-1" },
      resourceMatch: { kind: "environment", value: "production" },
    });
  });

  it("turns a guardrail off without resending its matches", async () => {
    expect(
      await saveEdit(guardrail, () =>
        fireEvent.click(screen.getByLabelText("Enabled"))
      )
    ).toEqual({ enabled: false });
  });

  it("widens a limit from one group to people outside the organization", async () => {
    expect(
      await saveEdit(guardrail, () =>
        fill("Applies To", "external_to_organization")
      )
    ).toEqual({ principalMatch: { kind: "external_to_organization" } });
  });

  it("edits a Cedar guardrail only as Cedar", async () => {
    const data = await saveEdit(
      { ...guardrail, authored: true, actions: ["*"], cedarText: "forbid(a);" },
      () => {
        expect(screen.queryByLabelText("Forbidden Actions")).toBeNull();
        expect(screen.queryByLabelText("Applies To")).toBeNull();
        fill("Cedar Policy", "forbid(b);");
      }
    );
    expect(data).toEqual({ cedarText: "forbid(b);" });
  });

  it("leaves the labels a Cedar guardrail reads unlocked when told to", async () => {
    const folderGuardrail = {
      ...guardrail,
      node: { type: "organizational_unit", id: "f-1" },
      authored: true,
      cedarText: "forbid(a);",
    } as Guardrail;
    const data = await saveEdit(folderGuardrail, () => {
      fill("Cedar Policy", "forbid(b);");
      fireEvent.click(screen.getByLabelText("Lock the labels it reads"));
    });
    expect(data).toEqual({ cedarText: "forbid(b);", lockLabelKeys: [] });
  });
});
