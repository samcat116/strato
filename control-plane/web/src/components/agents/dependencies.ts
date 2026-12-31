import type { Agent, NodeDependencyObservation } from "@/types/api";

type DependencyID = NodeDependencyObservation["id"];

/** Every dependency by name, in the order the page lists them. */
export const DEPENDENCY_NAMES: Record<DependencyID, string> = {
  libvirt: "libvirt",
  qemu_img: "qemu-img",
  firecracker: "Firecracker",
  sandbox_guest_image: "Sandbox image",
  ovn_ovs: "OVN and OVS",
  frr: "FRR",
  coredns: "CoreDNS",
  tayga: "Tayga (NAT64)",
  site_uplink: "Site uplink",
  spire: "SPIRE agent",
  host_storage: "Storage folders",
  host_memory_profile: "Host memory",
  ceph_client: "Ceph client",
  ceph_cluster: "Ceph cluster host",
  alloy: "Grafana Alloy",
};

/**
 * What only some hosts need. The agent reports it on every host, so a host
 * without it isn't broken.
 */
const OPTIONAL: DependencyID[] = ["libvirt", "qemu_img", "ceph_client"];

export type DependencyState =
  | "working"
  | "not-needed"
  | "not-installed"
  | "checking"
  | "attention"
  | "failed";

export function dependencyState(
  observation: NodeDependencyObservation,
): DependencyState {
  if (observation.desiredState === "disabled") return "not-needed";
  if (
    OPTIONAL.includes(observation.id) &&
    observation.reason?.code === "missing_binary"
  ) {
    return "not-installed";
  }
  switch (observation.functionalState) {
    case "healthy":
      return "working";
    case "degraded":
      return "attention";
    case "unhealthy":
      return "failed";
    default:
      return "checking";
  }
}

export const STATE_LABELS: Record<DependencyState, string> = {
  working: "Working",
  "not-needed": "Not needed",
  "not-installed": "Not installed",
  checking: "Checking",
  attention: "Needs attention",
  failed: "Not working",
};

/** What is wrong on the host in a few words, for a list of agents. */
export function dependencyProblem(
  agent: Agent,
): { text: string; failed: boolean } | undefined {
  // An offline agent's last report says nothing about now.
  if (!agent.isOnline) return undefined;
  const problems = agent.dependencyObservations.filter((observation) =>
    ["attention", "failed"].includes(dependencyState(observation)),
  );
  if (problems.length === 0) return undefined;
  const failed = problems.some((item) => dependencyState(item) === "failed");
  return {
    text:
      problems.length === 1
        ? `${DEPENDENCY_NAMES[problems[0].id]} ${STATE_LABELS[dependencyState(problems[0])].toLowerCase()}`
        : `${problems.length} dependency problems`,
    failed,
  };
}
