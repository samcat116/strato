import type { Volume, VolumeIOLimits } from "@/types/api";

const MIB = 1024 ** 2;

function describe({ iopsTotal, bpsTotal }: VolumeIOLimits): string {
  return [
    iopsTotal ? `${iopsTotal.toLocaleString()} IOPS` : null,
    bpsTotal
      ? `${(bpsTotal / MIB).toLocaleString(undefined, { maximumFractionDigits: 2 })} MiB/s`
      : null,
  ]
    .filter(Boolean)
    .join(" · ");
}

/**
 * The volume's I/O caps, if it has any. The agent reports back what it applied,
 * so limits it hasn't confirmed yet say so rather than read as in force.
 */
export function VolumeIOLimitsSummary({ volume }: { volume: Volume }) {
  const requested = describe(volume.ioLimits ?? {});
  if (!requested) return null;
  const isApplied = describe(volume.appliedIOLimits ?? {}) === requested;

  return (
    <p className="text-xs text-muted-foreground">
      Limit: {requested}
      {!isApplied && " (not applied yet)"}
    </p>
  );
}
