import { describe, expect, it } from "vitest";
import { resourceClassSummary } from "./resource-class-summary";

const GIB = 1024 ** 3;

describe("resourceClassSummary", () => {
  it("names the fixed default when nothing was admitted yet", () => {
    expect(resourceClassSummary({})).toBe("Fixed default · 1:1");
  });

  it("shows what a burstable workload takes from its host", () => {
    expect(
      resourceClassSummary({
        resourceClass: {
          kind: "burstable",
          cpuAllocationRatio: 4,
          memoryAllocationRatio: 1,
          cpuWeight: 100,
          memoryHighPercent: 80,
          hardLimitPolicy: "guestAndBackend",
          maxCPUPressure10: 10,
          maxMemoryPressure10: 5,
          maxTelemetryAgeSeconds: 60,
          siteID: "00000000-0000-0000-0000-00000000000a",
          classID: "00000000-0000-0000-0000-000000000002",
          revision: 3,
        },
        resourceClassKind: "burstable",
        admittedReservation: {
          grantedCPUs: 1,
          guestCommitmentBytes: 2 * GIB,
          cpuMicroUnits: 250_000,
          discountedGuestBytes: 2 * GIB,
          backendOverheadBytes: GIB / 4,
        },
        effectiveMemoryReservationBytes: 2.5 * GIB,
      })
    ).toBe("Revision 3 · reserves 0.25 CPU and 2.5 GiB");
  });
});
