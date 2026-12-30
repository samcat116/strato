import Link from "next/link";

import type { AgentDrainWorkload } from "@/types/api";

/** "1 VM", "2 VMs and 1 sandbox". */
export function countWorkloads(workloads: AgentDrainWorkload[]): string {
  const vms = workloads.filter(({ kind }) => kind === "virtual_machine").length;
  const sandboxes = workloads.length - vms;
  return [
    vms > 0 && `${vms} ${vms === 1 ? "VM" : "VMs"}`,
    sandboxes > 0 && `${sandboxes} ${sandboxes === 1 ? "sandbox" : "sandboxes"}`,
  ]
    .filter(Boolean)
    .join(" and ");
}

export function workloadsBy(
  workloads: AgentDrainWorkload[],
  outcome: AgentDrainWorkload["outcome"]
): AgentDrainWorkload[] {
  return workloads.filter((workload) => workload.outcome === outcome);
}

/** Workloads by name, each with why it stays or what it waits for. */
export function DrainWorkloadList({
  workloads,
  label,
}: {
  workloads: AgentDrainWorkload[];
  label: string;
}) {
  return (
    <ul
      aria-label={label}
      className="max-h-56 divide-y divide-foreground/10 overflow-y-auto rounded-md border border-foreground/10 text-sm"
    >
      {workloads.map((workload) => (
        <li key={workload.id} className="px-3 py-2">
          <p className="truncate font-medium">
            {workload.name ? (
              <Link
                href={`/${workload.kind === "sandbox" ? "sandboxes" : "vms"}/${workload.id}`}
                className="hover:text-info"
              >
                {workload.name}
              </Link>
            ) : (
              <span className="text-muted-foreground">
                {workload.kind === "sandbox" ? "A sandbox" : "A VM"} you can&apos;t see
              </span>
            )}
          </p>
          {workload.reason && (
            <p className="text-muted-foreground">{workload.reason}</p>
          )}
        </li>
      ))}
    </ul>
  );
}
