import type { ReleaseHost } from "@/lib/api/release";
import type { HostSetupChange } from "@/types/api";

/** What an update does to a host, sorted by who has to act. */
export interface HostEffects {
  /** Strato makes these during the update, and nobody notices. */
  automatic: HostSetupChange[];
  /** The update stops until an operator makes these. */
  before: HostSetupChange[];
  /** These wait until an operator makes them. */
  after: HostSetupChange[];
  /** The update stops at these, and the host keeps its version. */
  obstacles: string[];
  /** Whether the new version could compare the host. */
  isKnown: boolean;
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
  const manual = changes.filter((change) => !isAutomatic(change));
  // Strato sets the host up before it looks for what is missing.
  const obstacles = host.obstacles.filter(
    ({ changeId }) => !automatic.some(({ id }) => id === changeId),
  );
  const isObstacle = (change: HostSetupChange) =>
    obstacles.some(({ changeId }) => changeId === change.id);
  return {
    automatic,
    before: manual.filter(isObstacle),
    after: manual.filter((change) => !isObstacle(change)),
    obstacles: obstacles.map(({ summary }) => summary),
    isKnown: !!setup && !setup.problem,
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
      `${count(host.runningVMs, "running or paused VM")} ${host.runningVMs === 1 ? "shuts down and has" : "shut down and have"} to boot again.`,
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
  const known = effects.filter(({ isKnown }) => isKnown);
  const changed = known.filter(
    ({ automatic, before, after }) =>
      automatic.length + before.length + after.length > 0,
  ).length;
  const waiting = known.filter(
    ({ before, after }) => before.length + after.length > 0,
  ).length;
  const unknown = effects.length - known.length;
  const stopped = effects.filter(({ obstacles }) => obstacles.length > 0).length;
  return [
    known.length > 0 &&
      `${changed === 0 ? "None" : changed} of ${count(known.length, "checked host")} ${changed === 1 ? "changes" : "change"} besides the agent.`,
    waiting > 0 && `${waiting} ${waiting === 1 ? "needs" : "need"} you.`,
    unknown > 0 && `What changes on ${count(unknown, "host")} isn't known.`,
    stopped > 0 &&
      `${stopped} can't be updated before something is fixed.`,
  ]
    .filter(Boolean)
    .join(" ");
}
