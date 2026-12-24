import { formatMemory } from "@/lib/format-bytes";
import type { VM } from "@/types/api";

type Classified = Pick<VM, "resourceClass" | "resourceClassKind" | "admittedReservation" | "effectiveMemoryReservationBytes">;

const cpus = new Intl.NumberFormat("en-US", { maximumFractionDigits: 2 });

/** What a workload was admitted with: its policy revision and what it takes from its host. */
export function resourceClassSummary(workload: Classified): string {
  const revision = workload.resourceClass ? `Revision ${workload.resourceClass.revision}` : "Fixed default · 1:1";
  const reservation = workload.admittedReservation;
  if (!reservation || workload.effectiveMemoryReservationBytes == null) return revision;
  const cpu = cpus.format(reservation.cpuMicroUnits / 1_000_000);
  return `${revision} · reserves ${cpu} CPU and ${formatMemory(workload.effectiveMemoryReservationBytes)}`;
}
