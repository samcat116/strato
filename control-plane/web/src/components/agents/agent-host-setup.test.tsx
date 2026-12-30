import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";
import type { Agent, HostSetupReport } from "@/types/api";
import { AgentHostSetup, isHostSetupBehind } from "./agent-host-setup";

function agent(hostSetup?: HostSetupReport): Agent {
  return { hostSetup } as Agent;
}

const behind: HostSetupReport = {
  mode: "managed",
  changes: [
    { id: "coredns", summary: "Update CoreDNS from 1.11.1 to 1.12.0.", needsOperator: false },
    {
      id: "frr-daemons",
      summary: "Turn on FRR's bgpd and restart FRR.",
      interrupts: "At a BGP site this host drops its sessions.",
      needsOperator: true,
    },
    {
      id: "libvirt-version",
      summary: "Update libvirt from 10.0.0 to at least 11.2.0.",
      needsOperator: true,
      conflict: "Strato doesn't replace the libvirt that a host has.",
    },
  ],
};

describe("AgentHostSetup", () => {
  afterEach(cleanup);

  it("lists what would change on a host that is behind, and what that interrupts", () => {
    render(<AgentHostSetup agent={agent(behind)} />);
    expect(screen.getByText("Behind by 3 changes")).toBeVisible();
    expect(screen.getByText("Not recorded")).toBeVisible();
    expect(screen.getByText("Update CoreDNS from 1.11.1 to 1.12.0.")).toBeVisible();
    expect(screen.getByText("At a BGP site this host drops its sessions.")).toBeVisible();
    expect(screen.getByText("Strato doesn't replace the libvirt that a host has.")).toBeVisible();
    expect(screen.getByText("sudo strato-agent host setup")).toBeVisible();
    expect(isHostSetupBehind(agent(behind))).toBe(true);
  });

  it("says that a host is up to date, and since which version", () => {
    const setup = { mode: "managed", appliedVersion: "v0.1.7", changes: [] };
    render(<AgentHostSetup agent={agent(setup)} />);
    expect(screen.getByText("Up to date")).toBeVisible();
    expect(screen.getByText("v0.1.7")).toBeVisible();
    expect(screen.queryByText("Would change")).toBeNull();
    expect(screen.queryByText("sudo strato-agent host setup")).toBeNull();
    expect(isHostSetupBehind(agent(setup))).toBe(false);
  });

  it("doesn't call a host up to date that it couldn't compare", () => {
    render(
      <AgentHostSetup
        agent={agent({ mode: "managed", changes: [], problem: "telemetry must be yes or no" })}
      />,
    );
    expect(screen.getByText("Unknown")).toBeVisible();
    expect(screen.getByText("telemetry must be yes or no")).toBeVisible();
    expect(screen.queryByText("Up to date")).toBeNull();
  });

  it("says when another tool manages the host", () => {
    render(<AgentHostSetup agent={agent({ mode: "external", changes: [] })} />);
    expect(screen.getByText("Managed by another tool")).toBeVisible();
    expect(screen.queryByText("Last set up with")).toBeNull();
  });

  it("shows nothing for an agent that doesn't report it", () => {
    const { container } = render(<AgentHostSetup agent={agent()} />);
    expect(container).toBeEmptyDOMElement();
  });
});
