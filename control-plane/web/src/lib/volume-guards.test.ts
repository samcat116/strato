import { describe, expect, it } from "vitest";
import type { Volume } from "@/types/api";
import { volumeCanBeCopied } from "./volume-guards";

function volume(overrides: Partial<Volume>): Volume {
  return {
    status: "available",
    poolMode: "local",
    conditions: {
      converged: true,
      targetGeneration: 1,
      observedGeneration: 1,
    },
    ...overrides,
  } as Volume;
}

describe("volumeCanBeCopied", () => {
  it("accepts a detached volume in any pool", () => {
    expect(volumeCanBeCopied(volume({}))).toBe(true);
    expect(volumeCanBeCopied(volume({ poolMode: "ceph" }))).toBe(true);
    expect(volumeCanBeCopied(volume({ poolMode: undefined }))).toBe(true);
  });

  it("accepts a volume in use only in a Ceph pool", () => {
    const inUse = { status: "attached", vmId: "vm-1" } as const;
    expect(volumeCanBeCopied(volume({ ...inUse, poolMode: "ceph" }))).toBe(true);
    expect(volumeCanBeCopied(volume({ ...inUse, poolMode: "local" }))).toBe(false);
    expect(volumeCanBeCopied(volume({ ...inUse, poolMode: undefined }))).toBe(false);
  });

  it("rejects a volume that is still being changed", () => {
    expect(
      volumeCanBeCopied(
        volume({
          poolMode: "ceph",
          conditions: {
            converged: false,
            targetGeneration: 2,
            observedGeneration: 1,
          },
        })
      )
    ).toBe(false);
  });
});
