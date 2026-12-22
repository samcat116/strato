import { cleanup, render } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";

import type { Volume, VolumeIOLimits } from "@/types/api";
import { VolumeIOLimitsSummary } from "./volume-io-limits-summary";

afterEach(cleanup);

function summary(ioLimits?: VolumeIOLimits, appliedIOLimits?: VolumeIOLimits) {
  const volume = { ioLimits, appliedIOLimits } as Volume;
  return render(<VolumeIOLimitsSummary volume={volume} />).container.textContent;
}

describe("VolumeIOLimitsSummary", () => {
  it("shows limits the agent applied without a caveat", () => {
    expect(summary({ iopsTotal: 500 }, { iopsTotal: 500 })).toBe("Limit: 500 IOPS");
    expect(summary()).toBe("");
  });

  it("flags different limits even when they read the same", () => {
    const text = summary({ bpsTotal: 1_048_576 }, { bpsTotal: 1_048_577 });
    expect(text).toBe("Limit: 1 MiB/s (not applied yet)");
  });

  it("keeps showing a cleared limit until the agent removes it", () => {
    expect(summary(undefined, { iopsTotal: 500 })).toBe(
      "Limit: 500 IOPS (not removed yet)"
    );
  });
});
