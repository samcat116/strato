import type { Volume, VolumeIOLimits } from "@/types/api";

const MIB = 1024 ** 2;

function describe({ iopsTotal, bpsTotal }: VolumeIOLimits): string {
  return [
    iopsTotal ? `${iopsTotal.toLocaleString()} IOPS` : null,
    bpsTotal
      ? `${(bpsTotal / MIB).toLocaleString(undefined, { maximumFractionDigits: 3 })} MiB/s`
      : null,
  ]
    .filter(Boolean)
    .join(" · ");
}

/**
 * The volume's I/O caps, if it has any. The agent reports back what it applied,
 * so a change it hasn't confirmed yet says so rather than reads as in force.
 */
export function VolumeIOLimitsSummary({ volume }: { volume: Volume }) {
  const requested = volume.ioLimits ?? {};
  const applied = volume.appliedIOLimits ?? {};
  // Compared as numbers: different limits can round to the same text.
  const isApplied =
    requested.iopsTotal === applied.iopsTotal &&
    requested.bpsTotal === applied.bpsTotal;

  const limits = describe(requested);
  const remaining = describe(applied);
  if (!limits && !remaining) return null;

  return (
    <p className="text-xs text-muted-foreground">
      {limits
        ? `Limit: ${limits}${isApplied ? "" : " (not applied yet)"}`
        : `Limit: ${remaining} (not removed yet)`}
    </p>
  );
}
