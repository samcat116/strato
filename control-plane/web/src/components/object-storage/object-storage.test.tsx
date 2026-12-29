import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { ApiError } from "@/lib/api/client";
import {
  bucketsApi,
  objectStorageApi,
  objectStorageGatewaysApi,
  type Bucket,
  type ObjectStorageGateway,
  type ObjectStorageKey,
  type ObjectStorageSpace,
} from "@/lib/api/object-storage";
import { sitesApi } from "@/lib/api/sites";
import * as hooks from "@/lib/hooks";
import * as confirmation from "@/providers/confirmation-provider";
import type { CephCluster, Site } from "@/types/api";
import {
  BucketFormDialog,
  CreateKeyDialog,
  EmptyBucketDialog,
  GatewayDialog,
  KeySecretDialog,
  KeyTable,
  RotateKeyDialog,
  SpaceDialog,
} from ".";

vi.mock("@/lib/hooks/use-label-keys", () => ({
  useLabelKeys: () => [],
  useOwnLabels: () => ({ isLoading: false, isError: false }),
}));

const sites = [
  { id: "s1", name: "east" },
  { id: "s2", name: "west" },
] as Site[];
const space = (siteId: string, more: Partial<ObjectStorageSpace> = {}) =>
  ({ projectId: "p1", siteId, reservedGB: 100, status: "ready", ...more }) as ObjectStorageSpace;
const bucket = (name: string, more: Partial<Bucket> = {}) =>
  ({
    id: `b-${name}`,
    name,
    projectId: "p1",
    siteId: "s1",
    status: "ready",
    versioning: false,
    objectLock: false,
    publicRead: false,
    ...more,
  }) as Bucket;
const accessKey = {
  id: "k1",
  name: "backup",
  accessKeyId: "AKTEST",
  projectId: "p1",
  siteId: "s1",
  access: "read",
  buckets: [{ id: "b-assets", name: "assets" }],
  endpoint: "https://s3.example.com",
  status: "ready",
} as ObjectStorageKey;

function show(element: React.ReactElement) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  render(<QueryClientProvider client={client}>{element}</QueryClientProvider>);
}
const type = (label: string | RegExp, value: string) =>
  fireEvent.change(screen.getByLabelText(label), { target: { value } });
const press = (name: string) => fireEvent.click(screen.getByRole("button", { name }));
const allow = (publish: boolean) =>
  vi.spyOn(hooks, "usePermissions").mockReturnValue({ permissions: { publish } } as unknown as ReturnType<
    typeof hooks.usePermissions
  >);

beforeEach(() => void allow(true));
afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe("buckets", () => {
  const open = (existing?: Bucket) => {
    const onSaved = vi.fn();
    show(
      <BucketFormDialog
        bucket={existing}
        projectId="p1"
        spaces={[space("s1")]}
        sites={sites}
        onClose={() => {}}
        onSaved={onSaved}
      />
    );
    return onSaved;
  };

  it("creates one at the only site with space, versioned when it has object lock", async () => {
    const create = vi.spyOn(bucketsApi, "create").mockResolvedValue(bucket("assets"));
    const onSaved = open();
    type("Name", "assets");
    fireEvent.click(screen.getByLabelText("Object lock"));
    expect(screen.getByLabelText<HTMLInputElement>("Versioning")).toBeDisabled();
    press("Create Bucket");
    await waitFor(() => expect(onSaved).toHaveBeenCalled());
    expect(create.mock.calls[0][0]).toMatchObject({
      name: "assets",
      projectId: "p1",
      siteId: "s1",
      objectLock: true,
      versioning: true,
      publicRead: false,
      expirationDays: undefined,
    });
  });

  it("sends only what an edit changed", async () => {
    const update = vi.spyOn(bucketsApi, "update").mockResolvedValue(bucket("assets"));
    open(bucket("assets", { expirationDays: 30, versioning: true }));
    type("Delete objects after (days)", "");
    press("Save Changes");
    await waitFor(() => expect(update).toHaveBeenCalledWith("b-assets", { expirationDays: 0 }));
  });

  it("offers public buckets only to those who may publish them", () => {
    allow(false);
    open();
    expect(screen.queryByLabelText("Public")).toBeNull();
  });

  it("empties one only after its name was typed", async () => {
    const empty = vi.spyOn(bucketsApi, "empty").mockResolvedValue(bucket("assets"));
    show(<EmptyBucketDialog bucket={bucket("assets")} onClose={() => {}} onSaved={() => {}} />);
    expect(screen.getByRole("button", { name: "Delete All Objects" })).toBeDisabled();
    type(/Name of the bucket/, "assets");
    press("Delete All Objects");
    await waitFor(() => expect(empty).toHaveBeenCalledWith("b-assets"));
  });
});

describe("access keys", () => {
  it("offers the buckets of the chosen site alone", async () => {
    const create = vi.spyOn(objectStorageApi, "createKey").mockResolvedValue(accessKey);
    const onCreated = vi.fn();
    show(
      <CreateKeyDialog
        projectId="p1"
        spaces={[space("s1"), space("s2")]}
        buckets={[
          bucket("assets"),
          bucket("old", { status: "deleting" }),
          bucket("logs", { siteId: "s2" }),
        ]}
        sites={sites}
        onClose={() => {}}
        onCreated={onCreated}
      />
    );
    type("Name", "backup");
    type("Site", "s1");
    expect(screen.queryByLabelText("old")).toBeNull();
    expect(screen.queryByLabelText("logs")).toBeNull();
    expect(screen.getByRole("button", { name: "Create Access Key" })).toBeDisabled();
    fireEvent.click(screen.getByLabelText("assets"));
    press("Create Access Key");
    await waitFor(() => expect(onCreated).toHaveBeenCalledWith(accessKey));
    expect(create).toHaveBeenCalledWith("p1", "s1", {
      name: "backup",
      access: "read",
      bucketIds: ["b-assets"],
      expiresAt: undefined,
    });
  });

  it("rotates with the overlap that was chosen", async () => {
    const rotate = vi.spyOn(objectStorageApi, "rotateKey").mockResolvedValue(accessKey);
    show(<RotateKeyDialog accessKey={accessKey} onClose={() => {}} onCreated={() => {}} />);
    type("The old key", "0");
    press("Create New Key");
    await waitFor(() => expect(rotate).toHaveBeenCalledWith(accessKey, { overlapHours: 0 }));
  });

  it("shows the secret with what a client needs beside it", () => {
    show(<KeySecretDialog accessKey={{ ...accessKey, secretAccessKey: "SECRET" }} onClose={() => {}} />);
    for (const text of ["AKTEST", "SECRET", "https://s3.example.com"]) {
      expect(screen.getByText(text)).toBeInTheDocument();
    }
  });

  it("asks before it revokes, and can't rotate a key twice", async () => {
    vi.spyOn(confirmation, "confirmAction").mockResolvedValueOnce(false).mockResolvedValue(true);
    const revoke = vi.spyOn(objectStorageApi, "revokeKey").mockResolvedValue(accessKey);
    const onChanged = vi.fn();
    show(
      <KeyTable
        keys={[{ ...accessKey, replacedById: "k2" }]}
        sites={sites}
        isLoading={false}
        canCreate
        canRevoke
        onRotate={() => {}}
        onChanged={onChanged}
      />
    );
    expect(screen.getByRole("button", { name: "Rotate backup" })).toBeDisabled();
    press("Revoke backup");
    await waitFor(() => expect(confirmation.confirmAction).toHaveBeenCalledTimes(1));
    expect(revoke).not.toHaveBeenCalled();
    press("Revoke backup");
    await waitFor(() => expect(onChanged).toHaveBeenCalled());
    expect(revoke).toHaveBeenCalledTimes(1);
  });
});

describe("space", () => {
  it("offers sites with a gateway where the project has none yet", async () => {
    vi.spyOn(objectStorageGatewaysApi, "get").mockImplementation(async (id) => {
      if (id === "s3") throw new ApiError(404, "Not found");
      return { siteId: id } as unknown as ObjectStorageGateway;
    });
    const reserve = vi.spyOn(objectStorageApi, "reserve").mockResolvedValue(space("s2"));
    show(
      <SpaceDialog
        projectId="p1"
        projectName="platform"
        taken={["s1"]}
        sites={[...sites, { id: "s3", name: "lab" } as Site]}
        onClose={() => {}}
        onSaved={() => {}}
      />
    );
    await screen.findByRole("option", { name: "west" });
    expect(screen.queryByRole("option", { name: "east" })).toBeNull();
    expect(screen.queryByRole("option", { name: "lab" })).toBeNull();
    type("Site", "s2");
    type("Size (GiB)", "50");
    press("Reserve Space");
    await waitFor(() => expect(reserve).toHaveBeenCalledWith("p1", "s2", 50));
  });
});

describe("a site's gateway", () => {
  const gateway = {
    endpoint: "https://s3.example.com",
    adminEndpoint: "https://s3.example.com",
    accessKey: "ADMIN",
    health: "error",
    lastError: "the gateway doesn't know this access key",
  } as ObjectStorageGateway;

  it("keeps the stored secret key until the access key changes", async () => {
    vi.spyOn(objectStorageGatewaysApi, "get").mockResolvedValue(gateway);
    const save = vi.spyOn(objectStorageGatewaysApi, "save").mockResolvedValue(gateway);
    show(<GatewayDialog site={sites[0]} onClose={() => {}} />);
    expect(await screen.findByText(gateway.lastError!)).toBeInTheDocument();
    expect(screen.getByLabelText("Admin endpoint (optional)")).toHaveValue("");

    type("Administrator's access key", "OTHER");
    expect(screen.getByRole("button", { name: "Save Changes" })).toBeDisabled();
    type("Administrator's secret key", "s3cret");
    press("Save Changes");
    await waitFor(() =>
      expect(save).toHaveBeenCalledWith("s1", {
        endpoint: "https://s3.example.com",
        accessKey: "OTHER",
        secretKey: "s3cret",
        adminEndpoint: undefined,
        caCertificates: undefined,
      })
    );
  });

  it("registers one where there is none", async () => {
    vi.spyOn(sitesApi, "getCephCluster").mockRejectedValue(new ApiError(404, "Not found"));
    vi.spyOn(objectStorageGatewaysApi, "get").mockRejectedValue(new ApiError(404, "Not found"));
    show(<GatewayDialog site={sites[0]} onClose={() => {}} />);
    expect(await screen.findByRole("button", { name: "Register Gateway" })).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Remove Gateway" })).toBeNull();
  });

  describe("on the site's own Ceph cluster", () => {
    const host = (name: string) => ({ name, disks: [{ state: "up" }] });
    const cluster = {
      managed: true,
      management: { pool: { name: "strato" }, hosts: ["a", "b", "c", "d"].map(host) },
    } as unknown as CephCluster;
    const managed = {
      ...gateway,
      health: "unknown",
      lastError: null,
      managed: {
        hostname: "s3.example.com",
        port: 443,
        virtualAddress: "10.0.0.50",
        dataLayout: "erasure-2-2",
        hostnames: [],
        isRunning: false,
        issue: "The storage controller is offline",
        certificateExpiresAt: new Date(Date.now() + 5 * 86_400_000).toISOString(),
      },
    } as ObjectStorageGateway;

    it("is offered first where the cluster can hold data", async () => {
      vi.spyOn(objectStorageGatewaysApi, "get").mockRejectedValue(new ApiError(404, "Not found"));
      vi.spyOn(sitesApi, "getCephCluster").mockResolvedValue(cluster);
      const save = vi.spyOn(objectStorageGatewaysApi, "saveManaged").mockResolvedValue(managed);
      show(<GatewayDialog site={sites[0]} onClose={() => {}} />);
      expect(await screen.findByLabelText("Runs on")).toHaveValue("managed");
      expect(screen.getByRole("option", { name: /needs 6 hosts/ })).toBeDisabled();
      type("Host name", "s3.example.com");
      type("Address", "10.0.0.50");
      type("How objects are kept", "erasure-2-2");
      type("Certificate", "CERTIFICATE\n");
      type("Private key", "KEY\n");
      press("Set Up Gateway");
      await waitFor(() =>
        expect(save).toHaveBeenCalledWith("s1", {
          hostname: "s3.example.com",
          port: 443,
          virtualAddress: "10.0.0.50",
          certificate: "CERTIFICATE",
          privateKey: "KEY",
          caCertificates: undefined,
          dataLayout: "erasure-2-2",
        })
      );
    });

    it("keeps objects the way the cluster did for the gateway before", async () => {
      vi.spyOn(objectStorageGatewaysApi, "get").mockRejectedValue(new ApiError(404, "Not found"));
      vi.spyOn(sitesApi, "getCephCluster").mockResolvedValue({
        ...cluster,
        management: { ...cluster.management!, objectDataLayout: "erasure-2-2" },
      });
      const save = vi.spyOn(objectStorageGatewaysApi, "saveManaged").mockResolvedValue(managed);
      show(<GatewayDialog site={sites[0]} onClose={() => {}} />);
      const layout = await screen.findByLabelText("How objects are kept");
      expect(layout).toHaveValue("erasure-2-2");
      expect(layout).toBeDisabled();
      type("Host name", "s3.example.com");
      type("Address", "10.0.0.50");
      type("Certificate", "CERTIFICATE");
      type("Private key", "KEY");
      press("Set Up Gateway");
      await waitFor(() => expect(save).toHaveBeenCalled());
      expect(save.mock.calls[0][1]).toMatchObject({ dataLayout: "erasure-2-2" });
    });

    it("can also be somebody else's gateway", async () => {
      vi.spyOn(objectStorageGatewaysApi, "get").mockRejectedValue(new ApiError(404, "Not found"));
      vi.spyOn(sitesApi, "getCephCluster").mockResolvedValue(cluster);
      show(<GatewayDialog site={sites[0]} onClose={() => {}} />);
      await screen.findByLabelText("Runs on");
      type("Runs on", "external");
      expect(screen.getByRole("button", { name: "Register Gateway" })).toBeEnabled();
      expect(screen.getByLabelText("Endpoint")).toBeInTheDocument();
    });

    it("says what is wrong while the gateway goes on running", async () => {
      vi.spyOn(objectStorageGatewaysApi, "get").mockResolvedValue({
        ...managed,
        health: "ok",
        managed: { ...managed.managed!, isRunning: true },
      });
      vi.spyOn(sitesApi, "getCephCluster").mockResolvedValue(cluster);
      show(<GatewayDialog site={sites[0]} onClose={() => {}} />);
      expect(await screen.findByText("The storage controller is offline")).toBeInTheDocument();
      expect(screen.queryByText(/The cluster is setting it up/)).toBeNull();
    });

    it("says what it waits for, and keeps the certificate when it changes", async () => {
      vi.spyOn(objectStorageGatewaysApi, "get").mockResolvedValue(managed);
      vi.spyOn(sitesApi, "getCephCluster").mockResolvedValue(cluster);
      const save = vi.spyOn(objectStorageGatewaysApi, "saveManaged").mockResolvedValue(managed);
      show(<GatewayDialog site={sites[0]} onClose={() => {}} />);
      expect(await screen.findByText("The storage controller is offline")).toBeInTheDocument();
      expect(screen.getByText(/The certificate ends on/)).toHaveClass("text-destructive");
      expect(screen.queryByLabelText("Runs on")).toBeNull();
      expect(screen.getByLabelText("How objects are kept")).toBeDisabled();
      type("Port", "8443");
      press("Save Changes");
      await waitFor(() => expect(save).toHaveBeenCalled());
      expect(save.mock.calls[0][1]).toMatchObject({
        port: 8443,
        dataLayout: "erasure-2-2",
        certificate: undefined,
        privateKey: undefined,
      });
    });
  });
});
