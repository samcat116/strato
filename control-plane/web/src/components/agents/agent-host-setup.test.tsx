import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";
import type { Agent, HostSetupReport } from "@/types/api";
import { AgentHostSetup, hasSecurityUpdate, isHostSetupBehind } from "./agent-host-setup";

function agent(
  hostSetup?: Partial<HostSetupReport>,
  autoUpdate = false,
): Agent {
  return {
    autoUpdate,
    hostSetup: hostSetup && { mode: "managed", changes: [], recentChanges: [], ...hostSetup },
  } as Agent;
}

const behind: Partial<HostSetupReport> = {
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

  it("points out a waiting security update, and leaves it to an operator", () => {
    const update = {
      id: "frr-update",
      summary: "Install a security update of FRR: 10.5.1-1ubuntu4 to 10.5.1-1ubuntu4.1.",
      needsOperator: true,
      updatesPackages: true,
    };
    const waiting = agent({ changes: [{ ...update, fixesSecurity: true }], makesChanges: true }, true);
    render(<AgentHostSetup agent={waiting} />);
    expect(screen.getByText("Security")).toBeVisible();
    expect(screen.getByText("sudo strato-agent host setup")).toBeVisible();
    expect(hasSecurityUpdate(waiting)).toBe(true);

    cleanup();
    const ordinary = agent({ changes: [update] });
    render(<AgentHostSetup agent={ordinary} />);
    expect(screen.queryByText("Security")).toBeNull();
    expect(hasSecurityUpdate(ordinary)).toBe(false);
    expect(hasSecurityUpdate(agent())).toBe(false);
  });

  it("warns when the host hasn't looked for package updates in a week", () => {
    const warning = /Newer security updates may be missing here/;
    const daysAgo = (days: number) => new Date(Date.now() - days * 86_400_000).toISOString();
    render(<AgentHostSetup agent={agent({ packagesCheckedAt: daysAgo(1) })} />);
    expect(screen.getByText("Looked for package updates")).toBeVisible();
    expect(screen.queryByText(warning)).toBeNull();
    cleanup();
    render(<AgentHostSetup agent={agent({ packagesCheckedAt: daysAgo(8) })} />);
    expect(screen.getByText(warning)).toBeVisible();
    cleanup();
    render(<AgentHostSetup agent={agent({})} />);
    expect(screen.queryByText("Looked for package updates")).toBeNull();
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

  it("asks for an operator only where Strato doesn't make the changes", () => {
    const changes = [{ id: "coredns", summary: "Update CoreDNS.", needsOperator: false }];
    const next = "Strato makes these changes by itself, one host at a time.";
    const command = "sudo strato-agent host setup";
    const shows = (setup: Partial<HostSetupReport>, autoUpdate: boolean) => {
      cleanup();
      render(<AgentHostSetup agent={agent(setup, autoUpdate)} />);
      expect(screen.queryByText(next) === null).toBe(screen.queryByText(command) !== null);
      return screen.queryByText(next) ? "Strato" : "operator";
    };
    expect(shows({ changes, makesChanges: true }, true)).toBe("Strato");
    expect(shows({ changes, makesChanges: true }, false)).toBe("operator");
    expect(shows({ changes }, true)).toBe("operator");
    expect(shows({ ...behind, makesChanges: true }, true)).toBe("operator");
  });

  it("lists what was changed last, the newest change first", () => {
    const change = { at: "2026-12-30T03:00:00Z", version: "v0.1.8" };
    const recentChanges = [
      { ...change, id: "frr-daemons", summary: "Turn on FRR's bgpd.", automatic: false },
      { ...change, id: "coredns", summary: "Update CoreDNS.", automatic: true },
    ];
    render(<AgentHostSetup agent={agent({ recentChanges })} />);
    const items = screen.getAllByRole("listitem").map((item) => item.textContent);
    expect(items).toHaveLength(2);
    expect(items[0]).toMatch(/^Update CoreDNS\..* with v0\.1\.8, by Strato$/);
    expect(items[1]).toMatch(/^Turn on FRR's bgpd\..* with v0\.1\.8, by an operator$/);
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
