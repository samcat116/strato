"use client";

import { LabelBadges, metadataTargets, useLabelSelection } from "@/components/metadata";
import { ResourceTable } from "@/components/ui/resource-table";
import { formatDateTime, formatRelative } from "@/lib/format-time";

import Link from "next/link";

import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { hasSecurityUpdate, isHostSetupBehind } from "./agent-host-setup";
import { AgentStatusBadge } from "./agent-status-badge";
import { dependencyProblem } from "./dependencies";
import { isPortInUse } from "./host-model";
import { PortGlyph } from "./port-glyph";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { AgentUpdateButton } from "./agent-update-action";
import { formatCapacity } from "@/lib/format-bytes";
import { useOrganization } from "@/providers/organization-provider";
import type { Agent } from "@/types/api";

/** How many ports a row draws; the words count all of them. */
const LISTED_PORTS = 6;

/** The host's ports as small drawings, with the counts in words. */
function AgentPorts({ agent }: { agent: Agent }) {
  const ports = agent.networkPorts;
  if (!ports) return <span className="text-muted-foreground">Not reported</span>;

  const up = ports.filter((port) => port.linkUp).length;
  const down = ports.filter((port) => !port.linkUp && isPortInUse(port)).length;
  return (
    <div className="space-y-1">
      <div className="flex gap-1">
        {ports.slice(0, LISTED_PORTS).map((port) => (
          <PortGlyph key={port.name} port={port} className="h-4" />
        ))}
      </div>
      <p className="text-xs text-muted-foreground">
        {up} of {ports.length} up
        {down > 0 && (
          <span className="text-warning">, {down} in use without a link</span>
        )}
      </p>
    </div>
  );
}

/** Names a dependency that doesn't work; the agent's page says why. */
function AgentProblem({ agent }: { agent: Agent }) {
  const problem = dependencyProblem(agent);
  if (!problem) return null;
  return (
    <p
      className={`mt-1 text-xs ${problem.failed ? "text-destructive" : "text-warning"}`}
    >
      {problem.text}
    </p>
  );
}

/** Why the last update of the agent didn't take. */
function AgentUpdateFailure({ agent }: { agent: Agent }) {
  if (!agent.updateFailureReason) return null;
  const text = `Update failed: ${agent.updateFailureReason}`;
  return (
    <p
      className="mt-1 line-clamp-3 max-w-sm text-xs whitespace-normal text-destructive"
      title={text}
    >
      {text}
    </p>
  );
}

interface AgentTableProps {
  agents: Agent[];
  /** The whole filtered list, when `agents` is one page of it. */
  allItems?: Agent[];
  isLoading?: boolean;
}

export function AgentTable({ agents, allItems, isLoading }: AgentTableProps) {
  const { organizations } = useOrganization();
  const { permissions } = usePermissions(
    agents.filter(agent => agent.isOnline && agent.updateAvailable).map(agent => ({
      key: agent.id,
      action: "agent:manage",
      node: { type: "agent", id: agent.id },
    }))
  );

  // Agents are dedicated to an org (or a folder within one); resolve names for
  // orgs the viewer can see, fall back to a shortened id otherwise.
  const ownerLabel = (agent: Agent) => {
    if (agent.organizationId) {
      const org = organizations.find((o) => o.id === agent.organizationId);
      return org?.name ?? `${agent.organizationId.slice(0, 8)}…`;
    }
    if (agent.organizationalUnitId) {
      return `Folder ${agent.organizationalUnitId.slice(0, 8)}…`;
    }
    return "—";
  };

  const selection = useLabelSelection(agents, metadataTargets.agent, allItems);

  return (
    <ResourceTable
      selection={selection.table}
      columns={[
        "Name",
        "Status",
        "Organization",
        "CPU",
        "Memory",
        "Ports",
        "Last Heartbeat",
      ]}
      isLoading={isLoading}
      isEmpty={agents.length === 0}
      emptyMessage="No agents yet. Add one to get started."
    >
      {agents.map((agent) => (
        <TableRow key={agent.id}>
          {selection.cell(agent)}
          <TableCell>
            <Link href={`/agents/${agent.id}`} className="font-medium text-foreground hover:text-info">{agent.name}</Link>
            {agent.hostname !== agent.name && (
              <p className="text-sm text-muted-foreground">{agent.hostname}</p>
            )}
            <p className="text-sm text-muted-foreground flex items-center gap-1.5">
              {agent.version}
              {agent.updateAvailable && (
                <Badge
                  variant="outline"
                  className="border-warning/50 text-warning"
                  title={
                    agent.targetVersion
                      ? `Update available: ${agent.targetVersion}`
                      : "Update available"
                  }
                >
                  Update available
                </Badge>
              )}
            </p>
            {hasSecurityUpdate(agent) ? (
              <p className="text-xs text-warning">Security update waiting</p>
            ) : (
              isHostSetupBehind(agent) && (
                <p className="text-xs text-muted-foreground">
                  Host setup is behind
                </p>
              )
            )}
            <LabelBadges labels={agent.labels} />
          </TableCell>
          <TableCell>
            <AgentStatusBadge status={agent.status} />
            {agent.cordoned && (
              <p className="mt-1 text-xs text-warning">
                {agent.drainStatus === "running" ? "Being emptied" : "Takes no new work"}
              </p>
            )}
            <AgentProblem agent={agent} />
            <AgentUpdateFailure agent={agent} />
          </TableCell>
          <TableCell className="text-foreground/80">{ownerLabel(agent)}</TableCell>
          <TableCell className="text-foreground/80">
            {agent.resources.availableCPU} / {agent.resources.totalCPU} cores
          </TableCell>
          <TableCell className="text-foreground/80">
            {formatCapacity(agent.resources.availableMemory)} /{" "}
            {formatCapacity(agent.resources.totalMemory)}
          </TableCell>
          <TableCell>
            <AgentPorts agent={agent} />
          </TableCell>
          <TableCell className="text-muted-foreground text-sm">
            {agent.lastHeartbeat ? (
              <time
                dateTime={agent.lastHeartbeat}
                title={formatDateTime(agent.lastHeartbeat)}
              >
                {formatRelative(agent.lastHeartbeat)}
              </time>
            ) : (
              "Never"
            )}
          </TableCell>
          <TableCell className="text-right">
            {permissions[agent.id] && <AgentUpdateButton agent={agent} compact />}
          </TableCell>
        </TableRow>
      ))}
    </ResourceTable>
  );
}
