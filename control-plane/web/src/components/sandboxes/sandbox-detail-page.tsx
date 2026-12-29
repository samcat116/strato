"use client";

import { RunCommand } from "@/components/terminal/run-command";

import { formatDate, formatDateTime, formatTime } from "@/lib/format-time";
import { resourceClassSummary } from "@/lib/resource-class-summary";

import { useState } from "react";
import Link from "next/link";
import dynamic from "next/dynamic";
import {
  Cpu,
  MemoryStick,
  HardDrive,
  Clock,
  ExternalLink,
  Terminal,
  ScrollText,
  GitFork,
  KeyRound,
  History,
  Network,
  Pencil,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { MetadataCard, metadataTargets } from "@/components/metadata";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import {
  DetailGrid,
  DetailPageHeader,
  DetailPageLoading,
  DetailPageMissing,
  DetailPageShell,
  StatCard,
} from "@/components/ui/detail-page-shell";
import { MachineAccess, PlaceAccess } from "@/components/policies";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { DetailQueryError } from "@/components/ui/detail-query-error";
import {
  SandboxStatusBadge,
  SandboxActions,
  SandboxLogViewer,
  SandboxTtlCard,
  SandboxSnapshotsCard,
  SandboxNetworkCard,
} from "@/components/sandboxes";
import { formatMemory } from "@/lib/format-bytes";
import {
  useInvalidateSandboxes,
  usePermissions,
  useSandbox,
} from "@/lib/hooks";
import { OpenPortDialog } from "@/components/sandboxes/open-port-dialog";
import { EditSandboxDialog } from "@/components/sandboxes/edit-sandbox-dialog";
import { OperationHistoryCard } from "@/components/workloads/operation-history-card";
import { ConvergenceFailureAlert } from "@/components/workloads/convergence-failure-alert";

// Dynamically import SandboxTerminal to avoid SSR issues with xterm.js
const SandboxTerminal = dynamic(
  () =>
    import("@/components/terminal/sandbox-terminal").then(
      (mod) => mod.SandboxTerminal
    ),
  {
    ssr: false,
    loading: () => (
      <div className="h-[500px] bg-background rounded-lg flex items-center justify-center">
        <p className="text-muted-foreground">Loading terminal...</p>
      </div>
    ),
  }
);

export function SandboxDetailPage({ id }: { id: string }) {
  const { data: sandbox, isLoading, error, refetch } = useSandbox(id);
  const invalidateSandboxes = useInvalidateSandboxes();
  const [isEditing, setIsEditing] = useState(false);
  const [isOpeningPort, setIsOpeningPort] = useState(false);
  const { permissions } = usePermissions([
    { key: "update", action: "sandbox:update", node: { type: "sandbox", id } },
    { key: "exec", action: "sandbox:exec", node: { type: "sandbox", id } },
  ]);

  if (!id) {
    return (
      <DetailPageMissing
        message="No sandbox ID provided"
        backHref="/sandboxes"
        backLabel="Back to Sandboxes"
      />
    );
  }

  if (isLoading) {
    return <DetailPageLoading />;
  }

  if (error || !sandbox) {
    return (
      <DetailQueryError
        resourceName="Sandbox"
        backHref="/sandboxes"
        backLabel="Back to Sandboxes"
        error={error}
        onRetry={() => void refetch()}
      />
    );
  }

  const entrypoint = sandbox.entrypoint?.join(" ");
  const cmd = sandbox.cmd?.join(" ");
  const envEntries = Object.entries(sandbox.env ?? {});
  const isRunning = sandbox.status === "Running" || sandbox.status === "Suspended";

  return (
    <DetailPageShell>
      <DetailPageHeader
        backHref="/sandboxes"
        backLabel="Back to Sandboxes"
        title={sandbox.name}
        badge={
          <SandboxStatusBadge
              status={sandbox.status}
              sandboxId={sandbox.id}
              exitCode={sandbox.exitCode}
          />
        }
        description={sandbox.image}
        descriptionClassName="text-muted-foreground mt-1 font-mono text-sm"
        actions={
          <div className="flex flex-wrap items-center gap-2">
            {permissions.exec && (
              <Button
                size="sm"
                variant="outline"
                onClick={() => setIsOpeningPort(true)}
                disabled={sandbox.status !== "Running"}
                title={
                  sandbox.status === "Running"
                    ? undefined
                    : "Start the sandbox to open a port"
                }
              >
                <ExternalLink />
                Open Port
              </Button>
            )}
            {permissions.exec && (
              <RunCommand key={sandbox.id} kind="sandbox" id={sandbox.id} name={sandbox.name} disabled={!isRunning} />
            )}
            {permissions.update && (
              <Button
                size="sm"
                variant="outline"
                onClick={() => setIsEditing(true)}
              >
                <Pencil />
                Edit
              </Button>
            )}
            <SandboxActions sandbox={sandbox} onActionComplete={invalidateSandboxes} />
          </div>
        }
      />

      <ConvergenceFailureAlert conditions={sandbox.conditions} />

      {/* Tabs */}
      <Tabs defaultValue="overview" className="w-full">
        <TabsList className="bg-card border-border">
          <TabsTrigger
            value="overview"
            className="data-[state=active]:bg-muted"
          >
            Overview
          </TabsTrigger>
          <TabsTrigger
            value="terminal"
            className="data-[state=active]:bg-muted"
            disabled={!isRunning}
          >
            <Terminal className="h-4 w-4" />
            Terminal
            {!isRunning && (
              <span className="ml-2 text-xs text-muted-foreground">
                (sandbox not running)
              </span>
            )}
          </TabsTrigger>
          <TabsTrigger value="logs" className="data-[state=active]:bg-muted">
            <ScrollText className="h-4 w-4" />
            Logs
          </TabsTrigger>
          <TabsTrigger value="network" className="data-[state=active]:bg-muted">
            <Network className="h-4 w-4" />
            Network
          </TabsTrigger>
          <TabsTrigger
            value="snapshots"
            className="data-[state=active]:bg-muted"
          >
            <GitFork className="h-4 w-4" />
            Snapshots
          </TabsTrigger>
          <TabsTrigger value="access" className="data-[state=active]:bg-muted">
            <KeyRound className="h-4 w-4" />
            Access
          </TabsTrigger>
          <TabsTrigger value="activity" className="data-[state=active]:bg-muted">
            <History className="h-4 w-4" />
            Activity
          </TabsTrigger>
        </TabsList>

        <TabsContent value="overview" className="space-y-6 mt-6">
          {/* Resources */}
          <DetailGrid>
            <StatCard title="Resource class" icon={<Cpu className="h-4 w-4" />}>
              <div className="text-xl font-bold capitalize">{sandbox.resourceClassKind ?? "guaranteed"}</div>
              <p className="text-xs text-muted-foreground">{resourceClassSummary(sandbox)}</p>
            </StatCard>
            <StatCard title="vCPUs" icon={<Cpu className="h-4 w-4" />}>
                <div className="text-xl font-bold text-foreground">
                  {sandbox.cpus}
                </div>
            </StatCard>
            <StatCard title="Memory" icon={<MemoryStick className="h-4 w-4" />}>
                <div className="text-xl font-bold text-foreground">
                  {formatMemory(sandbox.memory)}
                </div>
            </StatCard>
            {sandbox.disk != null && (
              <StatCard title="Disk" icon={<HardDrive className="h-4 w-4" />}>
                <div className="text-xl font-bold text-foreground">
                  {formatMemory(sandbox.disk)}
                </div>
              </StatCard>
            )}
            <SandboxTtlCard
              ttlSeconds={sandbox.ttlSeconds}
              expiresAt={sandbox.expiresAt}
            />
            <StatCard title="Created" icon={<Clock className="h-4 w-4" />}>
                <div className="text-sm font-medium text-foreground">
                  {formatDate(sandbox.createdAt)}
                </div>
                <p className="text-sm text-muted-foreground">
                  {formatTime(sandbox.createdAt)}
                </p>
            </StatCard>
          </DetailGrid>

          {/* Details */}
          <Card className="bg-card border-border">
            <CardHeader>
              <CardTitle className="text-lg font-semibold text-foreground">
                Details
              </CardTitle>
            </CardHeader>
            <CardContent className="space-y-4">
              <div className="grid grid-cols-2 gap-4 text-sm">
                <div>
                  <p className="text-muted-foreground">ID</p>
                  <p className="text-foreground font-mono">{sandbox.id}</p>
                </div>
                <div>
                  <p className="text-muted-foreground">Environment</p>
                  <p className="text-foreground">{sandbox.environment}</p>
                </div>
                {sandbox.restoredFromSnapshotId && (
                  <div className="col-span-2">
                    <p className="text-muted-foreground">
                      Restored from snapshot
                    </p>
                    <p className="text-foreground font-mono break-all">
                      {sandbox.restoredFromSnapshotId}
                    </p>
                  </div>
                )}
                <div className="col-span-2">
                  <p className="text-muted-foreground">Image Digest</p>
                  <p className="text-foreground font-mono break-all">
                    {sandbox.imageDigest ?? "Not yet resolved"}
                  </p>
                </div>
                <div>
                  <p className="text-muted-foreground">Hypervisor</p>
                  {sandbox.hypervisorId ? (
                    <Link
                      href={`/agents/${sandbox.hypervisorId}`}
                      className="text-info hover:text-info hover:underline font-mono"
                    >
                      {sandbox.hypervisorId}
                    </Link>
                  ) : (
                    <p className="text-foreground">Unassigned</p>
                  )}
                </div>
                {sandbox.exitCode != null && (
                  <div>
                    <p className="text-muted-foreground">Exit Code</p>
                    <p
                      className={
                        sandbox.exitCode === 0
                          ? "text-foreground font-mono"
                          : "text-destructive font-mono"
                      }
                    >
                      {sandbox.exitCode}
                    </p>
                  </div>
                )}
                <div>
                  <p className="text-muted-foreground">Last Updated</p>
                  <p className="text-foreground">
                    {formatDateTime(sandbox.updatedAt)}
                  </p>
                </div>
              </div>
            </CardContent>
          </Card>

          {/* Process configuration */}
          <Card className="bg-card border-border">
            <CardHeader>
              <CardTitle className="text-lg font-semibold text-foreground">
                Process
              </CardTitle>
            </CardHeader>
            <CardContent className="space-y-4 text-sm">
              <div>
                <p className="text-muted-foreground">Entrypoint</p>
                <p className="text-foreground font-mono">
                  {entrypoint || (
                    <span className="text-muted-foreground">
                      Image default
                    </span>
                  )}
                </p>
              </div>
              <div>
                <p className="text-muted-foreground">Command</p>
                <p className="text-foreground font-mono">
                  {cmd || (
                    <span className="text-muted-foreground">
                      Image default
                    </span>
                  )}
                </p>
              </div>
              <div>
                <p className="text-muted-foreground">Working Directory</p>
                <p className="text-foreground font-mono">
                  {sandbox.workingDir || (
                    <span className="text-muted-foreground">
                      Image default
                    </span>
                  )}
                </p>
              </div>
              <div>
                <p className="text-muted-foreground mb-1">
                  Environment ({envEntries.length})
                </p>
                {envEntries.length === 0 ? (
                  <p className="text-muted-foreground">No overrides</p>
                ) : (
                  <div className="space-y-1 font-mono text-xs">
                    {envEntries.map(([key, value]) => (
                      <div key={key} className="text-foreground break-all">
                        <span className="text-info">{key}</span>
                        {!sandbox.envValuesHidden && `=${value}`}
                      </div>
                    ))}
                  </div>
                )}
                {sandbox.envValuesHidden && (
                  <p className="text-muted-foreground mt-1 text-xs">
                    Values are shown to people who can run commands in this sandbox.
                  </p>
                )}
              </div>
            </CardContent>
          </Card>

          <MetadataCard target={metadataTargets.sandbox(sandbox)} />
        </TabsContent>

        <TabsContent value="terminal" className="mt-6">
          {isRunning ? (
            <Card className="bg-background border-border">
              <CardContent className="p-0">
                <SandboxTerminal
                  sandboxId={id}
                  className="h-[500px] rounded-lg overflow-hidden"
                />
              </CardContent>
            </Card>
          ) : (
            <Card className="bg-card border-border">
              <CardContent className="py-12 text-center">
                <Terminal className="h-12 w-12 text-muted-foreground mx-auto mb-4" />
                <p className="text-muted-foreground">
                  The terminal is only available when the sandbox is running.
                </p>
                <p className="text-muted-foreground text-sm mt-2">
                  Start the sandbox to open an exec session.
                </p>
              </CardContent>
            </Card>
          )}
        </TabsContent>

        <TabsContent value="logs" className="mt-6">
          <SandboxLogViewer sandboxId={id} />
        </TabsContent>

        <TabsContent value="network" className="mt-6">
          <SandboxNetworkCard sandbox={sandbox} />
        </TabsContent>

        <TabsContent value="snapshots" className="mt-6">
          <SandboxSnapshotsCard sandbox={sandbox} />
        </TabsContent>

        <TabsContent value="access" className="mt-6 space-y-6">
          <PlaceAccess type="sandbox" id={id} />
          <MachineAccess type="sandbox" id={id} />
        </TabsContent>

        <TabsContent value="activity" className="mt-6">
          <OperationHistoryCard kind="sandboxes" resourceId={id} />
        </TabsContent>
      </Tabs>
      {isOpeningPort && (
        <OpenPortDialog
          sandboxId={sandbox.id}
          sandboxName={sandbox.name}
          onClose={() => setIsOpeningPort(false)}
        />
      )}
      {isEditing && (
        <EditSandboxDialog
          sandbox={sandbox}
          onClose={() => setIsEditing(false)}
          onSaved={() => void invalidateSandboxes()}
        />
      )}
    </DetailPageShell>
  );
}
