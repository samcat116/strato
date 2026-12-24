import type { HostNetworkPort, Sandbox, VM } from "@/types/api";

const GIB = 1024 ** 3;

/** A VM or sandbox, as the drawing of its host shows it. */
export interface HostWorkload {
  id: string;
  kind: "vm" | "sandbox";
  name: string;
  href: string;
  status: string;
  /** What it was given. */
  cpus: number;
  memoryBytes: number;
  /** What it takes from the host, which is less in a burstable class. */
  reservedCPUs: number;
  reservedMemoryBytes: number;
}

type Reserving = Pick<
  VM & Sandbox,
  "memory" | "admittedReservation" | "effectiveMemoryReservationBytes"
>;

function reservation(workload: Reserving, cpus: number) {
  const admitted = workload.admittedReservation;
  return {
    cpus,
    memoryBytes: workload.memory,
    reservedCPUs: admitted ? admitted.cpuMicroUnits / 1_000_000 : cpus,
    reservedMemoryBytes:
      workload.effectiveMemoryReservationBytes ?? workload.memory,
  };
}

const listOrder = (status: string) =>
  status === "Error" ? 0 : status === "Running" ? 1 : 2;

/** The workloads on one host that the viewer can see: failed, running, others. */
export function hostWorkloads(
  agentId: string,
  vms: VM[],
  sandboxes: Sandbox[]
): HostWorkload[] {
  const here = (workload: { hypervisorId?: string | null }) =>
    workload.hypervisorId?.toLowerCase() === agentId.toLowerCase();
  const workloads: HostWorkload[] = [
    ...vms.filter(here).map((vm) => ({
      id: vm.id,
      kind: "vm" as const,
      name: vm.name,
      href: `/vms/${vm.id}`,
      status: vm.status === "Shutdown" ? "Stopped" : vm.status,
      ...reservation(vm, vm.cpu),
    })),
    ...sandboxes.filter(here).map((sandbox) => ({
      id: sandbox.id,
      kind: "sandbox" as const,
      name: sandbox.name,
      href: `/sandboxes/${sandbox.id}`,
      status: sandbox.status,
      ...reservation(sandbox, sandbox.cpus),
    })),
  ];
  return workloads.sort(
    (a, b) =>
      listOrder(a.status) - listOrder(b.status) ||
      a.name.localeCompare(b.name, undefined, { numeric: true })
  );
}

/** A part of a host's CPU or memory, in the unit of its total. */
export interface Share {
  start: number;
  end: number;
}

/**
 * Where one workload's share sits among the used squares. Workloads fill them
 * in list order; the host doesn't pin them to particular cores.
 */
export function workloadShare(
  workloads: HostWorkload[],
  id: string | null,
  amount: (workload: HostWorkload) => number,
  used: number
): Share | null {
  const index = workloads.findIndex((workload) => workload.id === id);
  if (index < 0) return null;
  const size = Math.min(amount(workloads[index]), used);
  const before = workloads
    .slice(0, index)
    .reduce((sum, workload) => sum + amount(workload), 0);
  // The agent's figures can be older than the list of workloads.
  const start = Math.min(before, used - size);
  return { start, end: start + size };
}

/** The smallest power of two that draws `total` with at most `limit` squares. */
export function unitsPerSquare(total: number, limit: number): number {
  let units = 1;
  while (total / units > limit) units *= 2;
  return units;
}

/** One square: the fractions of it that are used and that are highlighted. */
export interface Square {
  used: number;
  highlight: Share | null;
}

export function squares(
  total: number,
  used: number,
  highlight: Share | null,
  perSquare: number
): Square[] {
  const count = Math.max(0, Math.ceil(total / perSquare));
  return Array.from({ length: count }, (_, index) => {
    const within = (value: number) =>
      Math.min(1, Math.max(0, value / perSquare - index));
    const start = highlight ? within(highlight.start) : 0;
    const end = highlight ? within(highlight.end) : 0;
    return {
      used: within(used),
      highlight: end > start ? { start, end } : null,
    };
  });
}

export function toGiB(bytes: number): number {
  return bytes / GIB;
}

/** A core count, with a decimal only where a burstable class needs one. */
export function formatCores(cores: number): string {
  const rounded = Number(cores.toFixed(1));
  return `${rounded} ${rounded === 1 ? "core" : "cores"}`;
}

/** Whether Strato or the host's own traffic uses the port. */
export function isPortInUse(port: HostNetworkPort): boolean {
  return port.carriesVmUplink || port.carriesTunnels || port.carriesDefaultRoute;
}

/** What the port is for. Empty when the agent couldn't tell. */
export function portRole(port: HostNetworkPort): string {
  const host = port.carriesDefaultRoute ? "host" : "";
  const tunnels = port.carriesTunnels ? "tunnels" : "";
  const own = [host, tunnels].filter(Boolean).join(" and ");
  const role = [port.carriesVmUplink ? "VM uplink" : "", own]
    .filter(Boolean)
    .join(", ");
  if (role) return role[0].toUpperCase() + role.slice(1);
  if (!port.addresses) return "";
  return port.linkUp || port.addresses.length > 0 || port.attachedTo
    ? "Not used by Strato"
    : "Free";
}

const decimals = new Intl.NumberFormat("en-US", { maximumFractionDigits: 1 });

export function formatBitRate(bitsPerSecond: number): string {
  if (bitsPerSecond >= 1e9) return `${decimals.format(bitsPerSecond / 1e9)} Gb/s`;
  if (bitsPerSecond >= 1e6) return `${decimals.format(bitsPerSecond / 1e6)} Mb/s`;
  if (bitsPerSecond >= 1e3) return `${Math.round(bitsPerSecond / 1e3)} kb/s`;
  return `${bitsPerSecond} b/s`;
}

/** The link in a few words, such as `10 Gb/s`. */
export function portLink(port: HostNetworkPort): string {
  if (!port.linkUp) return isPortInUse(port) ? "Link down" : "No link";
  return port.speedMbps ? formatBitRate(port.speedMbps * 1e6) : "Link up";
}

/** The port to describe first: the one that VM traffic leaves through. */
export function mainPort(ports: HostNetworkPort[]): HostNetworkPort | undefined {
  return (
    ports.find((port) => port.carriesVmUplink) ??
    ports.find(isPortInUse) ??
    ports[0]
  );
}
