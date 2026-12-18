import { formatCapacity } from "@/lib/format-bytes";
import { formatRelative } from "@/lib/format-time";
import type { CephCapacityAssessment } from "@/types/api";

/**
 * Actual cluster consumption from the last `ceph df`, kept apart from quota,
 * which charges provisioned bytes (STR-163).
 */
export function describeCephCapacity(capacity: CephCapacityAssessment): string {
  const ceiling = `${Math.round(capacity.admissionCeilingRatio * 100)}%`;
  if (
    capacity.state === "unobserved" ||
    capacity.capacityBytes === undefined ||
    capacity.usedBytes === undefined
  ) {
    return "Cluster usage not observed yet · new volumes are not capacity-checked";
  }
  const used = `${formatCapacity(capacity.usedBytes)} of ${formatCapacity(
    capacity.capacityBytes
  )} used (${Math.floor((capacity.usedRatio ?? 0) * 100)}%)`;
  const observed = formatRelative(capacity.observedAt);
  switch (capacity.state) {
    case "near_full":
      return `${used} · at or above the ${ceiling} limit, new volumes refused · observed ${observed}`;
    case "stale":
      return `${used} · observation is stale (${observed}), new volumes are not capacity-checked`;
    default:
      return `${used} · new volumes refused from ${ceiling} · observed ${observed}`;
  }
}
