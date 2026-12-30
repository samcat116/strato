import type { ReleaseHost } from "@/lib/api/release";
import type { HostSetupChange } from "@/types/api";

/** What an update does to a host, sorted by who has to act. */
export interface HostEffects {
  /** Strato makes these during the update, and nobody notices. */
  automatic: HostSetupChange[];
  /** These wait until an operator makes them. */
  manual: HostSetupChange[];
  /** The update stops at these, and the host keeps its version. */
  obstacles: string[];
}

export function hostEffects(host: ReleaseHost): HostEffects {
  const setup = host.hostSetup;
  const isAutomatic = (change: HostSetupChange) =>
    host.autoUpdate &&
    !!setup?.makesChanges &&
    !change.needsOperator &&
    !change.conflict;
  const changes = setup?.changes ?? [];
  const automatic = changes.filter(isAutomatic);
  return {
    automatic,
    manual: changes.filter((change) => !isAutomatic(change)),
    // Strato sets the host up before it looks for what is missing.
    obstacles: host.obstacles
      .filter(({ changeId }) => !automatic.some(({ id }) => id === changeId))
      .map(({ summary }) => summary),
  };
}

const count = (n: number, one: string, many = `${one}s`) =>
  `${n} ${n === 1 ? one : many}`;

/** The workloads that the restart of the host's agent takes down. */
export function stoppedWorkloads(host: ReleaseHost): string[] {
  const stopped: string[] = [];
  // On a Mac the VMs are part of the agent's process.
  if (host.operatingSystem === "macos" && host.runningVMs > 0) {
    stopped.push(
      `${count(host.runningVMs, "running VM")} ${host.runningVMs === 1 ? "shuts" : "shut"} down and ${host.runningVMs === 1 ? "boots" : "boot"} again.`,
    );
  }
  if (host.sandboxes > 0) {
    stopped.push(`${count(host.sandboxes, "sandbox", "sandboxes")} may not survive.`);
  }
  return stopped;
}

/** One line for all hosts. Null until one of them has answered. */
export function summarize(hosts: ReleaseHost[]): string | null {
  const checked = hosts.filter((host) => host.state === "checked");
  if (checked.length === 0) return null;
  const effects = checked.map(hostEffects);
  const changed = effects.filter(
    ({ automatic, manual }) => automatic.length + manual.length > 0,
  ).length;
  const waiting = effects.filter(({ manual }) => manual.length > 0).length;
  const stopped = effects.filter(({ obstacles }) => obstacles.length > 0).length;
  return [
    `${changed === 0 ? "None" : changed} of ${count(checked.length, "checked host")} ${changed === 1 ? "changes" : "change"} besides the agent.`,
    waiting > 0 && `${waiting} ${waiting === 1 ? "needs" : "need"} you.`,
    stopped > 0 &&
      `${stopped} can't be updated before something is fixed.`,
  ]
    .filter(Boolean)
    .join(" ");
}
