"use client";

import { useState, type ReactNode } from "react";
import Link from "next/link";
import { ChevronRight } from "lucide-react";

import { Button } from "@/components/ui/button";
import { formatCapacity, formatMemory } from "@/lib/format-bytes";
import { useSandboxes, useVMs } from "@/lib/hooks";
import { cn } from "@/lib/utils";
import type { Agent } from "@/types/api";
import {
  formatCores,
  hostWorkloads,
  squares,
  toGiB,
  unitsPerSquare,
  workloadShare,
  type HostWorkload,
  type Square,
} from "./host-model";

/** How many workloads are listed before "Show More". */
const LISTED_WORKLOADS = 9;

function Squares({ squares, className }: { squares: Square[]; className: string }) {
  return (
    <div aria-hidden="true" className={cn("grid", className)}>
      {squares.map((square, index) => (
        <span
          key={index}
          className="relative aspect-square overflow-hidden border border-foreground/30"
        >
          <span
            className="absolute inset-y-0 left-0 bg-foreground/80"
            style={{ width: `${square.used * 100}%` }}
          />
          {square.highlight && (
            <span
              data-highlight
              className="absolute inset-y-0 bg-info"
              style={{
                left: `${square.highlight.start * 100}%`,
                right: `${(1 - square.highlight.end) * 100}%`,
              }}
            />
          )}
        </span>
      ))}
    </div>
  );
}

function PartHeading({ title, children }: { title: string; children: ReactNode }) {
  return (
    <div className="mb-3 flex items-baseline justify-between gap-3 text-sm">
      <h2 className="font-semibold text-foreground">{title}</h2>
      <p className="text-right text-muted-foreground">{children}</p>
    </div>
  );
}

function Note({ children }: { children: ReactNode }) {
  return <p className="mt-2 text-xs text-muted-foreground">{children}</p>;
}

function statusDot(status: string): string {
  switch (status) {
    case "Running":
      return "bg-success";
    case "Error":
      return "bg-destructive";
    case "Paused":
    case "Suspended":
    case "Starting":
    case "Stopping":
      return "bg-warning";
    default:
      return "border border-muted-foreground";
  }
}

function count(value: number, one: string, many: string): string {
  return `${value} ${value === 1 ? one : many}`;
}

function WorkloadRow({
  workload,
  picked,
  onPick,
}: {
  workload: HostWorkload;
  picked: boolean;
  onPick: () => void;
}) {
  return (
    <li className="flex items-center border-b border-border">
      <button
        type="button"
        aria-label={`${workload.name}, ${workload.status}, ${formatCores(workload.cpus)}, ${formatMemory(workload.memoryBytes)}`}
        aria-pressed={picked}
        onClick={onPick}
        className="flex min-w-0 flex-1 items-center gap-2 rounded-sm py-1.5 text-left outline-none hover:bg-muted/60 focus-visible:ring-2 focus-visible:ring-ring"
      >
        <span
          aria-hidden="true"
          className={cn("size-2 shrink-0 rounded-full", statusDot(workload.status))}
        />
        <span
          className={cn(
            "truncate",
            picked ? "font-semibold text-info" : "text-foreground"
          )}
        >
          {workload.name}
        </span>
        {workload.status !== "Running" && (
          <span className="text-xs text-muted-foreground">
            {workload.status}
          </span>
        )}
        <span className="ml-auto shrink-0 pl-2 text-right text-muted-foreground tabular-nums">
          {formatCores(workload.cpus)}
        </span>
        <span className="w-18 shrink-0 text-right text-muted-foreground tabular-nums">
          {formatMemory(workload.memoryBytes)}
        </span>
      </button>
      <Link
        href={workload.href}
        aria-label={`Open ${workload.name}`}
        className="ml-1 shrink-0 rounded-sm p-1 text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
      >
        <ChevronRight className="size-4" />
      </Link>
    </li>
  );
}

/**
 * What is inside the host: a square for every core and a few gibibytes, the
 * disk, and the VMs and sandboxes. Picking a workload colors its share.
 */
export function HostCapacity({ agent }: { agent: Agent }) {
  const vmsQuery = useVMs();
  const sandboxesQuery = useSandboxes();
  const [pickedId, setPickedId] = useState<string | null>(null);
  const [showsAll, setShowsAll] = useState(false);

  const { resources } = agent;
  const agentVMs = (vmsQuery.data ?? []).filter(
    (vm) => vm.hypervisorId?.toLowerCase() === agent.id.toLowerCase()
  );
  const workloads = hostWorkloads(
    agent.id,
    agentVMs,
    sandboxesQuery.data ?? []
  );
  const vmCount = workloads.filter(({ kind }) => kind === "vm").length;
  const sandboxCount = workloads.length - vmCount;
  const listed = showsAll ? workloads : workloads.slice(0, LISTED_WORKLOADS);
  const picked = workloads.find(({ id }) => id === pickedId);

  const usedCPUs = resources.totalCPU - resources.availableCPU;
  const cpusPerSquare = unitsPerSquare(resources.totalCPU, 128);
  const totalGiB = toGiB(resources.totalMemory);
  const usedBytes = resources.totalMemory - resources.availableMemory;
  const giBPerSquare = unitsPerSquare(totalGiB, 64);
  const committedDisk = resources.totalDisk - resources.availableDisk;

  // Guest-reported memory usage (virtio-balloon), for the VMs that report it.
  const reporting = agentVMs.filter((vm) => vm.guestMemoryUsedBytes != null);
  const guestUsedBytes = reporting.reduce(
    (sum, vm) => sum + (vm.guestMemoryUsedBytes ?? 0),
    0
  );

  const cpuSquares = squares(
    resources.totalCPU,
    usedCPUs,
    workloadShare(workloads, pickedId, (w) => w.reservedCPUs, usedCPUs),
    cpusPerSquare
  );

  return (
    <div className="grid gap-x-10 gap-y-8 text-sm @2xl:grid-cols-2 @4xl:grid-cols-[22fr_24fr_42fr]">
      <section>
        <PartHeading title="CPU">
          {resources.availableCPU} of {resources.totalCPU} cores free
        </PartHeading>
        <Squares
          squares={cpuSquares}
          className={
            cpuSquares.length > 64
              ? "grid-cols-16 gap-0.5"
              : "grid-cols-16 gap-1 @2xl:grid-cols-8"
          }
        />
        {cpusPerSquare > 1 && <Note>Each square is {cpusPerSquare} cores.</Note>}
      </section>

      <div className="space-y-6">
        <section>
          <PartHeading title="Memory">
            {formatCapacity(resources.availableMemory)} of{" "}
            {formatCapacity(resources.totalMemory)} free
          </PartHeading>
          <Squares
            squares={squares(
              totalGiB,
              toGiB(usedBytes),
              workloadShare(
                workloads,
                pickedId,
                (w) => toGiB(w.reservedMemoryBytes),
                toGiB(usedBytes)
              ),
              giBPerSquare
            )}
            className="grid-cols-16 gap-0.5"
          />
          <Note>
            Each square is {giBPerSquare} GiB.
            {reporting.length > 0 &&
              ` Guests are using ${formatCapacity(guestUsedBytes)} (${reporting.length} of ${count(agentVMs.length, "VM reports", "VMs report")} it).`}
          </Note>
        </section>

        <section>
          <PartHeading title="Disk">
            {formatCapacity(resources.availableDisk)} of{" "}
            {formatCapacity(resources.totalDisk)} free
          </PartHeading>
          <div aria-hidden="true" className="h-4 border border-foreground/30">
            <div
              className="h-full bg-foreground/80"
              style={{
                width: `${resources.totalDisk > 0 ? (committedDisk / resources.totalDisk) * 100 : 0}%`,
              }}
            />
          </div>
          <Note>
            The file system itself has {formatCapacity(resources.physicalFreeDisk)}{" "}
            free.
          </Note>
        </section>
      </div>

      <section className="@2xl:col-span-2 @4xl:col-span-1">
        <PartHeading
          title={
            sandboxCount > 0
              ? `${count(vmCount, "VM", "VMs")}, ${count(sandboxCount, "sandbox", "sandboxes")}`
              : count(vmCount, "VM", "VMs")
          }
        >
          {workloads.length > 0 && "Pick one to see its share"}
        </PartHeading>
        {workloads.length === 0 ? (
          <p className="text-muted-foreground">
            {vmsQuery.isLoading || sandboxesQuery.isLoading
              ? "Loading…"
              : "Nothing that you can see runs on this host."}
          </p>
        ) : (
          <ul className="border-t border-border">
            {listed.map((workload) => (
              <WorkloadRow
                key={workload.id}
                workload={workload}
                picked={workload.id === pickedId}
                onPick={() =>
                  setPickedId(workload.id === pickedId ? null : workload.id)
                }
              />
            ))}
          </ul>
        )}
        {workloads.length > LISTED_WORKLOADS && (
          <Button
            variant="link"
            size="sm"
            className="mt-1 h-auto p-0"
            onClick={() => setShowsAll(!showsAll)}
          >
            {showsAll
              ? "Show Fewer"
              : `Show ${workloads.length - LISTED_WORKLOADS} More`}
          </Button>
        )}
        <p aria-live="polite" className="sr-only">
          {picked &&
            `${picked.name} reserves ${formatCores(picked.reservedCPUs)} and ${formatMemory(picked.reservedMemoryBytes)}.`}
        </p>
      </section>
    </div>
  );
}
