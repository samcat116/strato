import { describe, expect, it } from "vitest";
import { identityDaemonStatus } from "./vm-identity-card";
import type { VM } from "@/types/api";

const now = Date.parse("2026-12-24T12:00:00Z");
const vm = { guestIdentityEnabled: true, status: "Running" } as VM;
const checkedAt = "2026-12-24T11:59:30Z";

describe("identity daemon status", () => {
  it("tells a missing daemon from an incompatible one", () => {
    for (const [daemon, status] of [
      ["connected", "Connected"], ["absent", "Not connected"], ["incompatible", "Incompatible"], ["unknown", "Unknown"],
    ] as const) {
      expect(identityDaemonStatus({ ...vm, guestIdentityObservation: { daemon, checkedAt } }, now)).toBe(status);
    }
  });
  it("does not trust a missing, old or future observation", () => {
    expect(identityDaemonStatus(vm, now)).toBe("Unknown");
    for (const at of ["2026-12-24T11:58:30Z", "2026-12-24T12:00:10Z", "invalid"]) {
      expect(identityDaemonStatus({ ...vm, guestIdentityObservation: { daemon: "connected", checkedAt: at } }, now))
        .toBe("Unknown");
    }
  });
  it("says why there is nothing to observe", () => {
    const guestIdentityObservation = { daemon: "connected", checkedAt } as const;
    expect(identityDaemonStatus({ ...vm, guestIdentityEnabled: false, guestIdentityObservation }, now)).toBe("Not installed");
    expect(identityDaemonStatus({ ...vm, status: "Shutdown", guestIdentityObservation }, now)).toBe("Not running");
  });
});
