"use client";

import { PlaceAccess } from "@/components/policies";
import {
  DetailPageHeader,
  DetailPageLoading,
  DetailPageMissing,
  DetailPageShell,
} from "@/components/ui/detail-page-shell";
import { Badge } from "@/components/ui/badge";
import { DetailQueryError } from "@/components/ui/detail-query-error";
import { AgentUpdateAction } from "@/components/agents/agent-update-action";
import { AgentAutoUpdate } from "@/components/agents/agent-auto-update";
import { AgentDependencies } from "@/components/agents/agent-dependencies";
import { AgentHostSetup } from "@/components/agents/agent-host-setup";
import { AgentWorkloadSafety } from "@/components/agents/agent-workload-safety";
import { MetadataCard, metadataTargets } from "@/components/metadata";
import { AgentStatusBadge } from "./agent-status-badge";
import { AgentDrainAction } from "@/components/agents/agent-drain-action";
import { AgentDrainNotice } from "@/components/agents/agent-drain-notice";
import { AgentForceOfflineAction } from "@/components/agents/agent-force-offline-action";
import { AgentRemoveAction } from "@/components/agents/agent-remove-action";
import { AgentRenewCredentialsAction } from "@/components/agents/agent-renew-credentials-action";
import { AgentResumeNotice } from "@/components/agents/agent-resume-notice";
import { AgentSiteField } from "@/components/agents/agent-site-field";
import {
  DetailRow,
  DetailRows,
  PageSection,
} from "@/components/agents/detail-rows";
import { isPortableCPUType } from "@/components/vms/vm-cpu-type-select";
import { HostDrawing, HostNetworking } from "@/components/agents/host-drawing";
import {
  formatDateTime,
  formatDuration,
  formatRelative,
} from "@/lib/format-time";
import { useAgent } from "@/lib/hooks";
import type { Agent } from "@/types/api";

function processor(agent: Agent): string {
  const { cpuModel, physicalCoreCount, logicalCoreCount } = agent.hostInfo ?? {};
  const cores = [
    physicalCoreCount != null && `${physicalCoreCount} physical`,
    logicalCoreCount != null && `${logicalCoreCount} logical`,
  ].filter(Boolean);
  return [
    cpuModel,
    cores.length > 0 && `${cores.join(", ")} cores`,
    agent.architecture,
  ]
    .filter(Boolean)
    .join(", ");
}

function boot(bootTime: string | null | undefined): string | undefined {
  if (!bootTime) return undefined;
  const seconds = (Date.now() - Date.parse(bootTime)) / 1000;
  return seconds >= 0
    ? `${formatDateTime(bootTime)}, up ${formatDuration(seconds)}`
    : formatDateTime(bootTime);
}

export function AgentDetailPage({ agentId: id }: { agentId: string }) {
  const { data: agent, isLoading, error, refetch } = useAgent(id);
  const capabilityLabels = [
    ...agent?.hypervisors
      .filter((hypervisor) => hypervisor.available)
      .flatMap((hypervisor) => [
        hypervisor.type === "qemu" ? "QEMU" : hypervisor.type === "firecracker" ? "Firecracker" : "Apple Virtualization",
        ...(hypervisor.supportsSnapshots
          ? [hypervisor.type === "qemu" ? "QEMU snapshots" : "Firecracker snapshots"]
          : []),
      ]) ?? [],
    ...(agent?.networkCapability === "overlay"
      ? ["Overlay networking"]
      : agent?.networkCapability === "user_mode"
        ? ["User-mode networking"]
        : []),
    ...(agent?.sandboxCapable ? ["Sandbox runtime"] : []),
    ...(agent?.sandboxNetworkingCapable ? ["Sandbox networking"] : []),
    ...(agent?.tpmCapable ? ["vTPM"] : []),
    ...(agent?.resolverCapable ? ["DNS resolver"] : []),
    ...(agent?.metadataServiceCapable ? ["Instance metadata"] : []),
  ];

  if (!id) {
    return (
      <DetailPageMissing
        message="No Agent ID provided"
        backHref="/agents"
        backLabel="Back to Agents"
      />
    );
  }

  if (isLoading) {
    return <DetailPageLoading />;
  }

  if (error || !agent) {
    return (
      <DetailQueryError
        resourceName="Agent"
        backHref="/agents"
        backLabel="Back to Agents"
        error={error}
        onRetry={() => void refetch()}
      />
    );
  }

  return (
    <DetailPageShell>
      <DetailPageHeader
        backHref="/agents"
        backLabel="Back to Agents"
        title={agent.name}
        badge={
          <AgentStatusBadge status={agent.isOnline ? "online" : "offline"} />
        }
        description={`${agent.hostname}, ${agent.lastHeartbeat ? `last heartbeat ${formatRelative(agent.lastHeartbeat)}` : "no heartbeat yet"}`}
        actions={
          <div className="flex flex-wrap items-center gap-2">
            <AgentRemoveAction agent={agent} />
            <AgentForceOfflineAction agent={agent} />
            <AgentRenewCredentialsAction agent={agent} />
            <AgentDrainAction agent={agent} />
            <AgentUpdateAction agent={agent} />
          </div>
        }
      />

      <AgentResumeNotice agent={agent} />
      <AgentDrainNotice agent={agent} />

      {/* Workloads held or teardowns refused (STR-98); renders nothing normally */}
      <AgentWorkloadSafety agent={agent} />

      <HostDrawing agent={agent} />

      <div className="grid gap-x-12 gap-y-8 pt-4 lg:grid-cols-2">
        <div className="min-w-0 space-y-8">
          <HostNetworking agent={agent} />
          <AgentDependencies agent={agent} />
          <AgentHostSetup agent={agent} />
          <AgentAutoUpdate agent={agent} />
        </div>

        <PageSection title="Details">
          <DetailRows>
            <DetailRow label="ID">
              <span className="font-mono text-xs/5">{agent.id}</span>
            </DetailRow>
            <DetailRow label="Version">
              <span className="flex flex-wrap items-center gap-2">
                {agent.version}
                {agent.updateAvailable && (
                  <Badge
                    variant="outline"
                    className="border-warning/50 text-warning"
                  >
                    {agent.targetVersion
                      ? `Update available: ${agent.targetVersion}`
                      : "Update available"}
                  </Badge>
                )}
              </span>
            </DetailRow>
            <DetailRow label="Registered">
              {agent.createdAt ? formatDateTime(agent.createdAt) : "Unknown"}
            </DetailRow>
            <DetailRow label="Site">
              <AgentSiteField agent={agent} />
            </DetailRow>
            <DetailRow label="Machine">{agent.hostInfo?.machineModel}</DetailRow>
            <DetailRow label="Processor">{processor(agent)}</DetailRow>
            <DetailRow label="CPU types">
              {agent.hypervisors
                .flatMap((hypervisor) => hypervisor.cpuTypes ?? [])
                .filter(isPortableCPUType)
                .join(", ")}
            </DetailRow>
            <DetailRow label="System">
              {[
                agent.hostInfo?.osName ?? agent.operatingSystem,
                agent.hostInfo?.kernelVersion &&
                  `kernel ${agent.hostInfo.kernelVersion}`,
              ]
                .filter(Boolean)
                .join(", ")}
            </DetailRow>
            <DetailRow label="Started">
              {boot(agent.hostInfo?.bootTime)}
            </DetailRow>
            <DetailRow label="Capabilities">
              {capabilityLabels.length > 0 && (
                <ul className="flex flex-wrap gap-1.5">
                  {capabilityLabels.map((capability) => (
                    <li key={capability}>
                      <Badge
                        variant="outline"
                        className="border-input text-foreground/80"
                      >
                        {capability}
                      </Badge>
                    </li>
                  ))}
                </ul>
              )}
            </DetailRow>
          </DetailRows>
        </PageSection>
      </div>

      <MetadataCard target={metadataTargets.agent(agent)} />
      <PlaceAccess type="agent" id={agent.id} />
    </DetailPageShell>
  );
}
