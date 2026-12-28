import { cleanup, render, screen, within } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";
import type { Agent, NodeDependencyObservation } from "@/types/api";
import { AgentDependencies } from "./agent-dependencies";
import { dependencyProblem } from "./dependencies";

function observation(
  id: NodeDependencyObservation["id"],
  values: Partial<NodeDependencyObservation> = {},
): NodeDependencyObservation {
  return {
    id,
    role: "compute",
    desiredState: "required",
    ownership: "observe_only",
    supervisorState: "active",
    compatibility: "compatible",
    functionalState: "healthy",
    checkedAt: "2026-12-28T05:00:00Z",
    consecutiveFailures: 0,
    remediationCount: 0,
    restartCount: 0,
    affectedCapabilities: [],
    ...values,
  };
}

function agent(
  dependencyObservations: NodeDependencyObservation[],
  isOnline = true,
): Agent {
  return {
    isOnline,
    dependencyObservations,
    dependencyObservationsReceivedAt: new Date(Date.now() - 7_200_000).toISOString(),
  } as Agent;
}

const missingCeph = observation("ceph_client", {
  functionalState: "unhealthy",
  reason: { code: "missing_binary", message: "Ceph RBD client tooling is not installed" },
});
const brokenLibvirt = observation("libvirt", {
  installedVersion: "11.6.0",
  daemonVersion: "11.0.0",
  compatibility: "incompatible",
  functionalState: "unhealthy",
  reason: { code: "incompatible_version", message: "libvirt 11.0.0 is older than required 11.5.0" },
});

function row(name: string) {
  return within(screen.getByText(name).parentElement!);
}

describe("AgentDependencies", () => {
  afterEach(cleanup);

  it("shows versions, and a working dependency's known problem", () => {
    render(
      <AgentDependencies
        agent={agent([
          observation("coredns", { installedVersion: "1.12.0" }),
          observation("host_storage"),
          observation("firecracker", {
            installedVersion: "1.16.1",
            reason: { code: "incompatible_version", message: "1.16.2 fixes this" },
          }),
        ])}
      />,
    );

    expect(row("CoreDNS").getByText("1.12.0")).toBeVisible();
    expect(row("CoreDNS").queryByText("Working")).toBeNull();
    expect(row("Storage folders").getByText("Working")).toBeVisible();
    expect(row("Firecracker").getByText("1.16.1")).toBeVisible();
    expect(row("Firecracker").getByText("1.16.2 fixes this")).toBeVisible();
  });

  it("says why a dependency doesn't work, with the running version", () => {
    render(<AgentDependencies agent={agent([brokenLibvirt])} />);

    expect(row("libvirt").getByText("11.0.0 running, 11.6.0 installed")).toBeVisible();
    expect(row("libvirt").getByText("Not working")).toBeVisible();
    expect(row("libvirt").getByText(/older than required/)).toBeVisible();
  });

  it("doesn't treat what the host can do without as a problem", () => {
    render(
      <AgentDependencies
        agent={agent([
          missingCeph,
          observation("ceph_cluster", {
            desiredState: "disabled",
            reason: { code: "missing_binary", message: "chrony is missing" },
          }),
          observation("frr", { desiredState: "disabled" }),
        ])}
      />,
    );

    expect(row("Ceph client").getByText("Not installed")).toBeVisible();
    expect(row("Not needed here").getByText("FRR, Ceph cluster host")).toBeVisible();
    expect(screen.queryByText("chrony is missing")).toBeNull();
  });

  it("dates the last report of an offline agent", () => {
    render(<AgentDependencies agent={agent([observation("spire")], false)} />);

    expect(screen.getByText(/^Last reported 2/)).toBeVisible();
  });

  it("renders nothing for an agent that reports no dependencies", () => {
    const { container } = render(<AgentDependencies agent={agent([])} />);
    expect(container).toBeEmptyDOMElement();
  });
});

describe("dependencyProblem", () => {
  const recovering = observation("ovn_ovs", { functionalState: "degraded" });

  it("names a single problem and counts several", () => {
    expect(dependencyProblem(agent([brokenLibvirt, missingCeph]))).toEqual({
      text: "libvirt not working", failed: true,
    });
    expect(dependencyProblem(agent([recovering]))).toEqual({
      text: "OVN and OVS needs attention", failed: false,
    });
    expect(dependencyProblem(agent([recovering, brokenLibvirt]))).toEqual({
      text: "2 dependency problems", failed: true,
    });
  });

  it("is silent about known problems, and about offline agents", () => {
    const warning = observation("ovn_ovs", {
      reason: { code: "incompatible_version", message: "26.03.3 fixes this" },
    });
    expect(dependencyProblem(agent([warning]))).toBeUndefined();
    expect(dependencyProblem(agent([brokenLibvirt], false))).toBeUndefined();
  });
});
