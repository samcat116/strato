import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, expect, it, vi } from "vitest";

import { bucketsApi, vmBucketsApi, type Bucket, type VMBucketAccess } from "@/lib/api/object-storage";
import * as permissions from "@/lib/hooks/use-permissions";
import * as confirmation from "@/providers/confirmation-provider";
import type { VM } from "@/types/api";
import { VMBucketsCard } from "./vm-buckets-card";

const vm = { id: "v1", name: "web", projectId: "p1", hypervisorType: "qemu" } as VM;
const bucket = (name: string, siteId = "s1") =>
  ({ id: `b-${name}`, name, siteId, projectId: "p1", status: "ready" }) as Bucket;
const none: VMBucketAccess = { vmId: "v1", buckets: [] };
const some: VMBucketAccess = {
  vmId: "v1",
  buckets: [{ id: "b-assets", name: "assets", access: "read" }],
  status: "ready",
  siteId: "s1",
  endpoint: "https://s3.example.com",
};

function show(access: VMBucketAccess, buckets: Bucket[], machine = vm) {
  vi.spyOn(vmBucketsApi, "get").mockResolvedValue(access);
  vi.spyOn(bucketsApi, "list").mockResolvedValue(buckets);
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return render(
    <QueryClientProvider client={client}>
      <VMBucketsCard vm={machine} />
    </QueryClientProvider>
  );
}
const allow = (update: boolean) =>
  vi.spyOn(permissions, "usePermissions").mockReturnValue({ permissions: { update } } as unknown as ReturnType<
    typeof permissions.usePermissions
  >);

beforeEach(() => void allow(true));
afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

it("gives a VM a bucket", async () => {
  const set = vi.spyOn(vmBucketsApi, "set").mockResolvedValue({ ...some, status: "pending" });
  show(none, [bucket("assets")]);
  fireEvent.click(await screen.findByRole("button", { name: "Add Bucket" }));
  fireEvent.change(screen.getByLabelText("Bucket"), { target: { value: "b-assets" } });
  fireEvent.change(screen.getByLabelText("Access"), { target: { value: "readWrite" } });
  fireEvent.click(screen.getAllByRole("button", { name: "Add Bucket" }).at(-1)!);
  await waitFor(() => expect(set).toHaveBeenCalledWith("v1", "b-assets", "readWrite"));
  expect(await screen.findByText("Pending")).toBeInTheDocument();
});

it("offers only the buckets of the site that the VM already uses", async () => {
  show(some, [bucket("assets"), bucket("logs"), bucket("far", "s2")]);
  await screen.findByText("Read");
  fireEvent.click(screen.getByRole("button", { name: "Add Bucket" }));
  const options = [...(screen.getByLabelText("Bucket") as HTMLSelectElement).options];
  expect(options.map(({ text }) => text)).toEqual(["Select a bucket", "logs"]);
});

it("takes a bucket away after a question, and says why a VM has no credentials", async () => {
  vi.spyOn(confirmation, "confirmAction").mockResolvedValue(true);
  const remove = vi.spyOn(vmBucketsApi, "remove").mockResolvedValue({ ...none, status: "deleting" });
  show({ ...some, issue: "The VM's instance metadata is off" }, [bucket("assets")]);
  expect(await screen.findByText("The VM's instance metadata is off")).toBeInTheDocument();
  fireEvent.click(screen.getByRole("button", { name: "Remove assets" }));
  await waitFor(() => expect(remove).toHaveBeenCalledWith("v1", "b-assets"));
  expect(await screen.findByText("Deleting")).toBeInTheDocument();
});

it("changes nothing without the permission", async () => {
  allow(false);
  show(some, [bucket("assets"), bucket("logs")]);
  await screen.findByText("assets");
  expect(screen.queryByRole("button", { name: "Add Bucket" })).not.toBeInTheDocument();
  expect(screen.queryByRole("button", { name: "Remove assets" })).not.toBeInTheDocument();
});

it("stays away where a VM can't use buckets, or there are none", async () => {
  const { container, unmount } = show(none, []);
  await waitFor(() => expect(bucketsApi.list).toHaveBeenCalled());
  expect(container).toBeEmptyDOMElement();
  unmount();
  vi.mocked(bucketsApi.list).mockClear();
  expect(
    show(none, [bucket("assets")], { ...vm, hypervisorType: "firecracker" }).container
  ).toBeEmptyDOMElement();
  expect(bucketsApi.list).not.toHaveBeenCalled();
});
