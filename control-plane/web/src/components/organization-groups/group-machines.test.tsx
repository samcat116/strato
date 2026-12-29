import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { api } from "@/lib/api/client";
import type { Group, GroupMachine } from "@/types/api";
import { GroupMachines } from "./group-machines";

vi.mock("@/lib/api/client", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@/lib/api/client")>()),
  api: { get: vi.fn(), post: vi.fn(), delete: vi.fn() },
}));
vi.mock("@/lib/hooks", async () => import("@/lib/hooks/use-groups"));
vi.mock("@/components/policies/use-policy-options", () => ({
  useNameOptions: () => ({
    principals: [
      { key: "user/bob", label: "Bob", group: "People", item: { type: "user", id: "bob" } },
      ...["web-1", "web-2"].map((id) => ({
        key: `virtual_machine/${id}`,
        label: id,
        group: "VMs",
        item: { type: "virtual_machine", id },
      })),
    ],
  }),
}));

const url = "/api/organizations/org/groups/group/machines";
let machines: GroupMachine[];

beforeEach(() => {
  machines = [{ type: "virtual_machine", id: "web-1", name: "web-1", project: "billing" }];
  vi.mocked(api.get).mockImplementation(async () => machines);
});
afterEach(() => {
  cleanup();
  vi.resetAllMocks();
});

const show = (canManage: boolean) =>
  render(
    <QueryClientProvider client={new QueryClient()}>
      <GroupMachines orgId="org" group={{ id: "group", name: "Ops" } as Group} canManage={canManage} />
    </QueryClientProvider>
  );

it("offers the machines that aren't in the group, and adds the one picked", async () => {
  vi.mocked(api.post).mockImplementation(async () => {
    machines = [...machines, { type: "virtual_machine", id: "web-2", name: "web-2" }];
  });
  show(true);
  expect(await screen.findByText("VM in billing")).toBeVisible();
  fireEvent.focus(screen.getByRole("combobox", { name: "Add a machine" }));
  expect(screen.getAllByRole("option").map((option) => option.textContent)).toEqual(["web-2"]);
  fireEvent.click(screen.getByRole("option", { name: "web-2" }));
  await waitFor(() =>
    expect(api.post).toHaveBeenCalledExactlyOnceWith(url, {
      machines: [{ type: "virtual_machine", id: "web-2" }],
    })
  );
  expect(await screen.findByLabelText("Remove web-2")).toBeVisible();
});

it("removes a machine", async () => {
  vi.mocked(api.delete).mockImplementation(async () => {
    machines = [];
  });
  show(true);
  fireEvent.click(await screen.findByLabelText("Remove web-1"));
  await waitFor(() =>
    expect(api.delete).toHaveBeenCalledExactlyOnceWith(`${url}/virtual_machine/web-1`)
  );
  expect(await screen.findByText("No machines in this group.")).toBeVisible();
});

it("only lists them for those who can't change the group", async () => {
  show(false);
  expect(await screen.findByText("web-1")).toBeVisible();
  expect(screen.queryByRole("combobox")).toBeNull();
  expect(screen.queryByLabelText("Remove web-1")).toBeNull();
});
