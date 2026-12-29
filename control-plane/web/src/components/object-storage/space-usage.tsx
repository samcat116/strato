import type { ObjectStorageSpace } from "@/lib/api/object-storage";
import { formatMemory } from "@/lib/format-bytes";
import { formatRelative } from "@/lib/format-time";
import { cn } from "@/lib/utils";

const GIB = 1024 ** 3;

/** How much of a project's reserved space is in use, and when that was measured. */
export function SpaceUsage({ space, label }: { space: ObjectStorageSpace; label: string }) {
  const { usage, reservedGB } = space;
  if (!usage) {
    return (
      <>
        <p>{reservedGB} GiB reserved</p>
        <p className="text-xs text-muted-foreground">Not measured yet</p>
      </>
    );
  }
  const percent = Math.min(100, Math.round((usage.bytes / (reservedGB * GIB)) * 100));
  const isFull = usage.bytes >= reservedGB * GIB;
  return (
    <div className="min-w-44 space-y-1">
      <p className="tabular-nums">
        {formatMemory(usage.bytes)}{" "}
        <span className="text-muted-foreground">of {reservedGB} GiB</span>
      </p>
      <div
        role="progressbar"
        aria-label={`Space in use at ${label}`}
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={percent}
        className="h-1.5 overflow-hidden rounded-full bg-muted"
      >
        <div
          className={cn(
            "h-full rounded-full",
            isFull ? "bg-destructive" : usage.isNearlyFull ? "bg-warning" : "bg-primary"
          )}
          style={{ width: `${percent}%` }}
        />
      </div>
      {usage.isNearlyFull && (
        <p className={cn("text-xs", isFull ? "text-destructive" : "text-warning")}>
          {isFull
            ? "Full. Uploads fail until you delete objects or reserve more."
            : "Almost full. Uploads fail once it is."}
        </p>
      )}
      <p className="text-xs text-muted-foreground">Measured {formatRelative(usage.measuredAt)}</p>
    </div>
  );
}
