import { useState, type ReactNode } from "react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { ResourceTable } from "@/components/ui/resource-table";
import { ResourceListControls, useLabeledResourceList } from "@/components/ui/resource-list-controls";
import { TableCell, TableRow } from "@/components/ui/table";
import type { Metadata } from "@/lib/metadata";
import type { LabelKey, OwnLabel } from "@/lib/hooks/use-label-keys";
import type { ActionCheckItem } from "@/types/api";
import {
  LabelBadges,
  MetadataCard,
  MetadataFields,
  MetadataRowAction,
  metadataTargets,
  projectNode,
  useLabelSelection,
  useMetadataDraft,
  type MetadataTarget,
} from ".";

const mocks = vi.hoisted(() => ({
  denied: new Set<string>(),
  toastError: vi.fn(),
  marked: [] as LabelKey[],
  own: [] as OwnLabel[],
  ownState: "loaded" as "loading" | "failed" | "loaded",
}));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: mocks.toastError } }));
vi.mock("@/lib/hooks/use-permissions", () => ({
  usePermissions: (checks: ActionCheckItem[]) => ({
    permissions: Object.fromEntries(
      checks.map(({ key, action, node }) => [
        key,
        !mocks.denied.has(action) && !mocks.denied.has(`${action}@${node.id}`),
      ])
    ),
  }),
}));
vi.mock("@/lib/hooks/use-label-keys", () => ({
  useLabelKeys: (place?: { id: string }) =>
    place ? [...mocks.marked, { key: "team", values: ["db", "web"] }] : [],
  useOwnLabels: (project?: string) => ({
    labels: project && mocks.ownState === "loaded" ? mocks.own : undefined,
    isLoading: !!project && mocks.ownState === "loading",
    isError: !!project && mocks.ownState === "failed",
  }),
}));

function target(id: string, metadata: Metadata) {
  return {
    name: id,
    noun: "volume",
    node: { type: "volume", id },
    place: { type: "project", id: "p-1" },
    action: "volume:update",
    metadata,
    queryKeys: ["volumes"],
    load: vi.fn(async () => metadata),
    save: vi.fn(async () => undefined),
  } satisfies MetadataTarget;
}

const show = (ui: ReactNode) =>
  render(ui, {
    wrapper: ({ children }) => (
      <QueryClientProvider client={new QueryClient()}>{children}</QueryClientProvider>
    ),
  });
const click = (name: string | RegExp) => fireEvent.click(screen.getByRole("button", { name }));
const type = (label: string, value: string) =>
  fireEvent.change(screen.getByLabelText(label), { target: { value } });

beforeEach(() => {
  mocks.denied = new Set();
  mocks.marked = [];
  mocks.own = [];
  mocks.ownState = "loaded";
  window.history.replaceState(null, "", "/volumes");
});
afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

describe("MetadataRowAction", () => {
  it.each([
    { denied: [], editable: ["Label", "Annotation"] },
    { denied: ["group:manage"], editable: ["Label"] },
    { denied: ["label:manage"], editable: ["Annotation"] },
    { denied: ["group:manage", "label:manage"], editable: [] },
  ])("edits what the user may of a group without $denied", ({ denied, editable }) => {
    denied.forEach((action) => mocks.denied.add(action));
    const group = metadataTargets.group({
      id: "g-1",
      name: "Payments",
      description: "",
      organizationId: "o-1",
      memberCount: 0,
      labels: { team: "payments" },
      annotations: { owner: "Kim" },
    });
    show(<MetadataRowAction target={group} />);
    click("Labels and annotations of Payments");
    for (const kind of ["Label", "Annotation"]) {
      const add = screen.queryByRole("button", { name: `Add ${kind}` });
      expect(add !== null, kind).toBe(editable.includes(kind));
    }
    expect(screen.queryAllByText("owner")).toHaveLength(editable.includes("Annotation") ? 0 : 1);
  });
});

describe("MetadataCard", () => {
  it("sends only the kind that was changed, and keeps line breaks", async () => {
    const volume = target("v-1", {
      labels: { team: "web" },
      annotations: { note: "one\ntwo", owner: "Kim" },
    });
    show(<MetadataCard target={volume} />);
    click("Edit Labels");
    expect(screen.getByLabelText("Annotation 1 value")).toHaveValue("one\ntwo");
    type("Annotation 2 value", "Sam");
    click("Save Changes");

    await waitFor(() =>
      expect(volume.save).toHaveBeenCalledWith({ annotations: { note: "one\ntwo", owner: "Sam" } })
    );
  });

  it("shows labels without letting somebody change them who may not", () => {
    mocks.denied.add("label:manage");
    show(<MetadataCard target={target("v-1", { labels: { team: "web" } })} />);
    click("Edit Labels");

    const dialog = within(screen.getByRole("dialog"));
    expect(dialog.getByText("team")).toBeInTheDocument();
    expect(dialog.getByText("You don't have permission to change labels here.")).toBeInTheDocument();
    expect(dialog.queryByRole("button", { name: "Add Label" })).toBeNull();
    expect(dialog.getByRole("button", { name: "Add Annotation" })).toBeEnabled();
  });

  it("can only be read by somebody who may not update the resource", () => {
    mocks.denied.add("volume:update");
    show(<MetadataCard target={target("v-1", { annotations: { owner: "Kim" } })} />);
    expect(screen.getByText("owner")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Edit Labels" })).toBeNull();
  });

  it("refuses a key that appears twice, and ignores a row left empty", async () => {
    const volume = target("v-1", { labels: { team: "web" } });
    show(<MetadataCard target={volume} />);
    click("Edit Labels");
    click("Add Label");
    click("Add Label");
    type("Label 2 key", "team");
    click("Save Changes");
    await waitFor(() =>
      expect(mocks.toastError).toHaveBeenCalledWith('The label "team" appears more than once')
    );
    expect(volume.save).not.toHaveBeenCalled();

    type("Label 2 key", "env");
    click("Save Changes");
    await waitFor(() =>
      expect(volume.save).toHaveBeenCalledWith({ labels: { env: "", team: "web" } })
    );
  });

  it("suggests the keys in use and the values each of them has", () => {
    show(<MetadataCard target={target("v-1", { labels: { team: "web" } })} />);
    click("Edit Labels");
    const options = (label: string) => {
      const list = screen.getByLabelText(label).getAttribute("list");
      return [...document.getElementById(list!)!.querySelectorAll("option")].map((o) => o.value);
    };
    expect(options("Label 1 key")).toEqual(["team"]);
    expect(options("Label 1 value")).toEqual(["db", "web"]);
  });

  it("keeps labels that others locked, and says which keys access rules read", async () => {
    const lock = (canManage: boolean) => ({
      id: `lock-${canManage}`,
      key: "class",
      place: { type: "organization" as const, id: "o-1", name: "Acme" },
      canManage,
    });
    mocks.marked = [
      { key: "class", values: [], locks: [lock(false)], usedInRules: true },
      { key: "zone", values: [], locks: [lock(true)] },
    ];
    const volume = target("v-1", { labels: { class: "prod", zone: "a" } });
    show(<MetadataCard target={volume} />);
    click("Edit Labels");
    expect(screen.getByLabelText("Label 1 key")).toBeDisabled();
    expect(screen.getByLabelText("Label 1 value")).toBeDisabled();
    expect(screen.getByRole("button", { name: "Remove label 1" })).toBeDisabled();
    expect(screen.getByText(/Changing it takes permission there/)).toBeInTheDocument();
    expect(screen.getByText("Used by access rules.")).toBeInTheDocument();
    expect(screen.getByLabelText("Label 2 value")).toBeEnabled();

    // A key that rules read as a label is no use as an annotation.
    click("Add Annotation");
    type("Annotation 1 key", "class");
    expect(screen.getByText(/not this annotation/)).toBeInTheDocument();
    type("Annotation 1 key", "note");
    expect(screen.queryByText(/not this annotation/)).toBeNull();

    type("Label 2 value", "b");
    click("Save Changes");
    await waitFor(() =>
      expect(volume.save).toHaveBeenCalledWith({
        labels: { class: "prod", zone: "b" },
        annotations: { note: "" },
      })
    );
  });
});

type Row = Metadata & { id: string };

function List({ targets }: { targets: (MetadataTarget & { node: { id: string } })[] }) {
  const byID = new Map(targets.map((one) => [one.node.id, one]));
  const rows: Row[] = targets.map(({ node, metadata }) => ({ id: node.id, ...metadata }));
  const list = useLabeledResourceList(rows, (row) => row.id, 2);
  const selection = useLabelSelection(
    list.pageItems,
    (row: Row) => byID.get(row.id)!,
    list.filteredItems
  );
  return (
    <>
      <ResourceListControls label="volumes" {...list.controls} />
      <ResourceTable
        selection={selection.table}
        columns={["Name"]}
        isEmpty={list.pageItems.length === 0}
        emptyMessage="None"
      >
        {list.pageItems.map((row) => (
          <TableRow key={row.id}>
            {selection.cell(row)}
            <TableCell>
              {row.id}
              <LabelBadges labels={row.labels} />
            </TableCell>
          </TableRow>
        ))}
      </ResourceTable>
    </>
  );
}

describe("a labeled list", () => {
  it("is filtered by label or annotation, and keeps that in its address", () => {
    const targets = [
      target("v-1", { labels: { team: "web" } }),
      target("v-2", { annotations: { team: "web" } }),
    ];
    show(<List targets={targets} />);
    click("Filter by Label");
    type("Key", "team");
    type("Value", "web");
    click("Add Filter");
    expect(screen.getByText("v-1")).toBeInTheDocument();
    expect(screen.queryByText("v-2")).toBeNull();
    expect(new URLSearchParams(window.location.search).getAll("filter")).toEqual(["label:team=web"]);

    click("Remove filter label:team=web");
    fireEvent.change(screen.getByLabelText("Filter by"), { target: { value: "annotation" } });
    fireEvent.change(screen.getByLabelText("Condition"), { target: { value: "missing" } });
    type("Key", "team");
    click("Add Filter");
    expect(screen.getByText("v-1")).toBeInTheDocument();
    expect(screen.queryByText("v-2")).toBeNull();
  });

  it("starts with the filters in its address", () => {
    window.history.replaceState(null, "", "/volumes?filter=!label%3Ateam&filter=nonsense");
    show(<List targets={[target("v-1", { labels: { team: "web" } }), target("v-2", {})]} />);
    expect(screen.queryByText("v-1")).toBeNull();
    expect(screen.getByText("v-2")).toBeInTheDocument();
  });

  it("labels everything selected, on every page, and keeps each one's other labels", async () => {
    const targets = [
      target("v-1", { labels: { team: "db", env: "prod" } }),
      target("v-2", {}),
      target("v-3", { labels: { team: "web" } }),
    ];
    // It got a label after the list was read.
    targets[1].load.mockResolvedValue({ labels: { new: "yes" } });
    show(<List targets={targets} />);
    fireEvent.click(screen.getByLabelText("Select all on this page"));
    expect(screen.getByText("2 selected")).toBeInTheDocument();
    click("Select All 3");
    click("Change Labels");
    type("Label 1 key", "team");
    type("Label 1 value", "web");
    fireEvent.click(screen.getByLabelText("env on 1"));
    fireEvent.click(
      within(screen.getByRole("dialog")).getByRole("button", { name: "Change Labels" })
    );

    await waitFor(() =>
      expect(targets[1].save).toHaveBeenCalledWith({ labels: { new: "yes", team: "web" } })
    );
    expect(targets[0].save).toHaveBeenCalledWith({ labels: { team: "web" } });
    expect(targets[2].save).not.toHaveBeenCalled();
  });

  it("says which one couldn't be labeled, and labels the rest", async () => {
    const targets = [target("v-1", {}), target("v-2", {})];
    targets[0].save.mockRejectedValue(new Error("It is being deleted"));
    show(<List targets={targets} />);
    fireEvent.click(screen.getByLabelText("Select all on this page"));
    click("Change Labels");
    type("Label 1 key", "team");
    fireEvent.click(
      within(screen.getByRole("dialog")).getByRole("button", { name: "Change Labels" })
    );

    await waitFor(() =>
      expect(mocks.toastError).toHaveBeenCalledWith(
        "1 of 2 volumes couldn't be changed. v-1: It is being deleted"
      )
    );
    expect(targets[1].save).toHaveBeenCalledWith({ labels: { team: "" } });
  });

  it("offers a checkbox only for what the user may label", () => {
    mocks.denied.add("label:manage@v-1");
    show(<List targets={[target("v-1", {}), target("v-2", {})]} />);
    expect(screen.queryByLabelText("Select v-1")).toBeNull();
    expect(screen.getByLabelText("Select v-2")).toBeInTheDocument();
    cleanup();

    // Labels are saved with an update, so they take that permission as well.
    mocks.denied.add("volume:update@v-2");
    show(<List targets={[target("v-2", {}), target("v-3", {})]} />);
    expect(screen.queryByLabelText("Select v-2")).toBeNull();
    expect(screen.getByLabelText("Select v-3")).toBeInTheDocument();
    cleanup();

    mocks.denied.add("label:manage");
    show(<List targets={[target("v-1", {}), target("v-2", {})]} />);
    expect(screen.queryByRole("checkbox")).toBeNull();
  });

  it("selects only what the user may label on the other pages too", () => {
    for (const id of ["v-1", "v-4"]) mocks.denied.add(`label:manage@${id}`);
    show(<List targets={["v-1", "v-2", "v-3", "v-4"].map((id) => target(id, {}))} />);
    fireEvent.click(screen.getByLabelText("Select all on this page"));
    click("Select All 2");
    expect(screen.getByText("2 selected")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: /Select All/ })).toBeNull();
  });
});

describe("labels of something new", () => {
  const save = vi.fn();
  function Form({ labels }: { labels?: Record<string, string> }) {
    const draft = useMetadataDraft({ labels });
    return (
      <>
        <MetadataFields draft={draft} node={projectNode("p-1")} labels={labels} />
        <button onClick={() => save(draft.changes())}>Create</button>
        <button onClick={() => draft.reset()}>Start Over</button>
      </>
    );
  }
  const created = () => {
    click("Create");
    return save.mock.lastCall?.[0];
  };
  const own = (key: string, values: string[], usedInPolicies = true) => ({
    key, values, usedInPolicies, prefill: usedInPolicies && values.length === 1,
  });

  it("fills in the user's own label that a policy goes by, which they can take out", () => {
    mocks.denied.add("label:manage");
    mocks.own = [own("team", ["payments"]), own("floor", ["3"], false)];
    show(<Form />);
    expect(created()).toEqual({ labels: { team: "payments" } });
    expect(screen.queryByRole("button", { name: "Add Label" })).toBeNull();

    fireEvent.change(screen.getByLabelText("team"), { target: { value: "" } });
    fireEvent.change(screen.getByLabelText("floor"), { target: { value: "0" } });
    expect(created()).toEqual({ labels: { floor: "3" } });
    expect(screen.getByText(/Policies here go by this label/)).toBeInTheDocument();

    click("Start Over");
    expect(created()).toEqual({ labels: { team: "payments" } });
  });

  it("doesn't fill in again what the user took out, after a look at another tab", () => {
    mocks.own = [own("team", ["payments"]), own("env", ["prod"])];
    function Tabs() {
      const draft = useMetadataDraft();
      const [open, setOpen] = useState(true);
      return (
        <>
          <button onClick={() => setOpen(!open)}>Switch</button>
          {open && <MetadataFields draft={draft} node={projectNode("p-1")} />}
          <button onClick={() => save(draft.changes())}>Create</button>
        </>
      );
    }
    show(<Tabs />);
    expect(created()).toEqual({ labels: { env: "prod", team: "payments" } });
    click("Remove label 2");
    click("Switch");
    click("Switch");
    expect(created()).toEqual({ labels: { env: "prod" } });
  });

  it("isn't sent before the user's own labels have arrived", () => {
    mocks.own = [own("team", ["payments"])];
    mocks.ownState = "loading";
    function Checked() {
      const draft = useMetadataDraft();
      return (
        <>
          <MetadataFields draft={draft} node={projectNode("p-1")} />
          <button onClick={() => save(draft.checkedChanges())}>Create</button>
        </>
      );
    }
    const { rerender } = render(<Checked />);
    expect(created()).toBeUndefined();
    expect(mocks.toastError).toHaveBeenCalledWith(
      "The labels of your groups are still loading. Try again in a moment."
    );
    mocks.ownState = "loaded";
    rerender(<Checked />);
    expect(created()).toEqual({ labels: { team: "payments" } });
  });

  it("can still be sent when the user's own labels can't be loaded, and says so", () => {
    mocks.ownState = "failed";
    show(<Form />);
    expect(screen.getByText(/The labels of your groups couldn't be loaded/)).toBeInTheDocument();
    expect(created()).toEqual({});
  });

  it("asks which one when the user has several", () => {
    mocks.own = [own("team", ["payments", "search"])];
    for (const mayLabel of [false, true]) {
      mocks.denied = new Set(mayLabel ? [] : ["label:manage"]);
      show(<Form />);
      expect(created()).toEqual({});
      fireEvent.change(screen.getByLabelText("team"), { target: { value: "1" } });
      expect(created()).toEqual({ labels: { team: "search" } });
      cleanup();
    }
  });

  it("asks when a policy blocks the labels together", () => {
    mocks.own = [own("team", ["payments"]), own("env", ["prod"])].map((label) => ({ ...label, prefill: false }));
    show(<Form />);
    expect(created()).toEqual({});
    fireEvent.change(screen.getByLabelText("env"), { target: { value: "0" } });
    expect(created()).toEqual({ labels: { env: "prod" } });
  });

  it("keeps what somebody typed who may set any label", () => {
    mocks.own = [own("team", ["payments"])];
    show(<Form />);
    type("Label 1 value", "web");
    click("Add Label");
    type("Label 2 key", "env");
    expect(created()).toEqual({ labels: { env: "", team: "web" } });
  });

  it("fills in nothing for a copy, which has the labels of its source", () => {
    mocks.own = [own("team", ["payments"])];
    show(<Form labels={{}} />);
    expect(created()).toEqual({});
  });

  it("says so when there is nothing the user may set", () => {
    mocks.denied.add("label:manage");
    show(<Form />);
    expect(screen.getByText("You don't have permission to change labels here.")).toBeInTheDocument();
  });
});
