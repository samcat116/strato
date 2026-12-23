"use client";

import { ResourceTable } from "@/components/ui/resource-table";
import { formatDateTime } from "@/lib/format-time";

import Link from "next/link";

import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { AgentStatusBadge } from "./agent-status-badge";
import { AgentUpdateAction } from "./agent-update-action";
import { formatCapacity } from "@/lib/format-bytes";
import { useOrganization } from "@/providers/organization-provider";
import type { Agent } from "@/types/api";

interface AgentTableProps {
  agents: Agent[];
  isLoading?: boolean;
}

export function AgentTable({ agents, isLoading }: AgentTableProps) {
  const { organizations } = useOrganization();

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

  return (
    <ResourceTable
      columns={[
        "Name",
        "Status",
        "Organization",
        "Hostname",
        "CPU",
        "Memory",
        "Last Heartbeat",
      ]}
      isLoading={isLoading}
      isEmpty={agents.length === 0}
      emptyMessage="No agents registered. Create a registration token to add an agent."
    >
      {agents.map((agent) => (
        <TableRow key={agent.id}>
          <TableCell>
            <Link href={`/agents/${agent.id}`} className="font-medium text-foreground hover:text-info">{agent.name}</Link>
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
          </TableCell>
          <TableCell>
            <AgentStatusBadge status={agent.status} />
          </TableCell>
          <TableCell className="text-foreground/80">{ownerLabel(agent)}</TableCell>
          <TableCell className="text-foreground/80">{agent.hostname}</TableCell>
          <TableCell className="text-foreground/80">
            {agent.resources.availableCPU} / {agent.resources.totalCPU} cores
          </TableCell>
          <TableCell className="text-foreground/80">
            {formatCapacity(agent.resources.availableMemory)} /{" "}
            {formatCapacity(agent.resources.totalMemory)}
          </TableCell>
          <TableCell className="text-muted-foreground text-sm">
            {agent.lastHeartbeat
              ? formatDateTime(agent.lastHeartbeat)
              : "Never"}
          </TableCell>
          <TableCell className="text-right">
            <AgentUpdateAction agent={agent} size="sm" />
          </TableCell>
        </TableRow>
      ))}
    </ResourceTable>
  );
}
