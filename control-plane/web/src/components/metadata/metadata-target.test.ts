import { readFileSync } from "node:fs";
import { beforeEach, describe, expect, it, vi } from "vitest";

import type { MetadataTarget } from ".";
import { metadataTargets } from "./metadata-target";

const get = vi.hoisted(() => vi.fn());
vi.mock("@/lib/api/client", () => ({ api: { get } }));

/**
 * The paths that the API answers a GET on, as patterns. They come from the
 * generated types, because CI runs these tests without the control plane's
 * openapi.yaml beside them, and checks that the types match it.
 */
const readable = readFileSync("src/types/openapi.ts", "utf8")
  .split(/^ {4}(?="\/)/m)
  .slice(1)
  .filter((path) => /^ {8}get: /m.test(path))
  .map((path) => new RegExp(`^${path.split('"')[1].replace(/\{\w+\}/g, "[^/]+")}$`));

const resource = { id: "r1", name: "nightly", volumeId: "v1", labels: { team: "web" }, annotations: {} };
const targets = metadataTargets as unknown as Record<string, (value: unknown) => unknown>;

describe("metadata targets", () => {
  beforeEach(() => {
    get.mockReset();
  });

  it.each(Object.keys(targets))("reads the current labels of a %s", async (kind) => {
    get.mockImplementation(async (path: string) => {
      expect(readable.some((pattern) => pattern.test(path)), path).toBe(true);
      return path.endsWith("/snapshots") ? { items: [resource], total: 1 } : resource;
    });
    // Some first take the resource that this one belongs to.
    const made = targets[kind](kind === "dnsRecord" ? { id: "z1" } : resource);
    const target = (typeof made === "function" ? made(resource) : made) as MetadataTarget;
    expect(await target.load()).toMatchObject({ labels: { team: "web" } });
  });

  it("says when a snapshot is gone", async () => {
    get.mockResolvedValue({ items: [], total: 0 });
    const target = metadataTargets.vmSnapshot("vm1")(resource as never);
    await expect(target.load()).rejects.toThrow("no longer exists");
  });
});
