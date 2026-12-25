import { describe, expect, it } from "vitest";
import { describeCephCapacity } from "./ceph-capacity";

const GIB = 1024 ** 3;
const observedAt = new Date(Date.now() - 2 * 60_000).toISOString();

describe("describeCephCapacity", () => {
  it("says an unobserved cluster is not capacity-checked", () => {
    expect(
      describeCephCapacity({
        state: "unobserved",
        admissionCeilingRatio: 0.85,
        acceptsNewStorage: true,
      })
    ).toBe("Cluster usage not observed yet · new volumes are not capacity-checked");
  });

  it("shows actual usage and the refusal threshold", () => {
    expect(
      describeCephCapacity({
        state: "available",
        capacityBytes: 100 * GIB,
        usedBytes: 50 * GIB,
        usedRatio: 0.5,
        observedAt,
        admissionCeilingRatio: 0.85,
        acceptsNewStorage: true,
      })
    ).toBe("50 GiB of 100 GiB used (50%) · new volumes refused from 85% · observed 2m ago");
  });

  it("says new volumes are refused once near full", () => {
    const text = describeCephCapacity({
      state: "near_full",
      capacityBytes: 100 * GIB,
      usedBytes: 90 * GIB,
      usedRatio: 0.9,
      observedAt,
      admissionCeilingRatio: 0.85,
      acceptsNewStorage: false,
    });
    expect(text).toContain("(90%)");
    expect(text).toContain("at or above the 85% limit, new volumes refused");
  });

  it("says when a single disk is what refuses new volumes", () => {
    const capacity = {
      capacityBytes: 100 * GIB,
      usedBytes: 60 * GIB,
      usedRatio: 0.6,
      observedAt,
      admissionCeilingRatio: 0.85,
      acceptsNewStorage: false,
    };
    expect(describeCephCapacity({ ...capacity, state: "near_full" })).toContain(
      "a disk is nearly full, new volumes refused"
    );
    expect(describeCephCapacity({ ...capacity, state: "full" })).toContain("Ceph takes no writes");
  });

  it("flags a stale observation", () => {
    expect(
      describeCephCapacity({
        state: "stale",
        capacityBytes: 100 * GIB,
        usedBytes: 90 * GIB,
        usedRatio: 0.9,
        observedAt,
        admissionCeilingRatio: 0.85,
        acceptsNewStorage: true,
      })
    ).toContain("observation is stale (2m ago)");
  });
});
