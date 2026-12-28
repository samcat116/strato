"use client";

import { useState, type FormEvent } from "react";
import { CheckCircle2, CircleAlert, CircleDashed, Loader2, Trash2 } from "lucide-react";
import { toast } from "sonner";

import { Badge } from "@/components/ui/badge";
import { DialogForm } from "@/components/ui/dialog-form";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { Button } from "@/components/ui/button";
import { DialogFooter } from "@/components/ui/dialog";
import { Field } from "@/components/ui/field";
import { WithInfo } from "@/components/ui/info-tip";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { StatusBadge, type StatusBadgeConfig } from "@/components/ui/status-badge";
import { ConvergenceFailureAlert } from "@/components/workloads/convergence-failure-alert";
import {
  useAgents,
  useCreateManagedCephCluster,
  useDeleteCephCluster,
  useStorageDevices,
  useUpdateStorageController,
} from "@/lib/hooks";
import { describeCephCapacity } from "@/lib/ceph-capacity";
import { formatCapacity } from "@/lib/format-bytes";
import { errorMessage } from "@/lib/errors";
import { confirmAction } from "@/providers/confirmation-provider";
import {
  CephCopies,
  CephDiskActions,
  CephHostActions,
  CephUpgrade,
  describeCephRecovery,
} from "./managed-ceph-operations";
import type {
  Agent,
  CephCluster,
  CephClusterDisk,
  CephClusterHealth,
  CephClusterHost,
  Site,
} from "@/types/api";

const healthConfig: Record<CephClusterHealth, StatusBadgeConfig> = {
  ok: { label: "Healthy", className: "bg-success/20 text-success border-success/30" },
  warning: { label: "Warning", className: "bg-warning/20 text-warning border-warning/30" },
  error: { label: "Error", className: "bg-destructive/20 text-destructive border-destructive/30" },
  unknown: { label: "Unknown", className: "bg-neutral/20 text-neutral border-neutral/30" },
};

/** Why an agent's host can't run Ceph yet, or undefined when it can. */
function missingForCeph(agent: Agent): string | undefined {
  if (agent.status !== "online") return "Offline";
  const observation = agent.dependencyObservations?.find((item) => item.id === "ceph_cluster");
  if (!observation) return "Its agent is too old for this, or hasn't reported yet";
  return observation.reason?.message;
}

/** Has Strato create a cluster on the site's own hosts. */
export function CreateManagedCephClusterForm({ site, onClose }: { site: Site; onClose: () => void }) {
  const agents = useAgents();
  const devices = useStorageDevices({ siteId: site.id });
  const create = useCreateManagedCephCluster(site.id);
  const [controller, setController] = useState("");
  const [clusterNetwork, setClusterNetwork] = useState("");
  const [isSingleCopy, setIsSingleCopy] = useState(false);
  const hosts = (agents.data ?? []).filter((agent) => agent.siteId === site.id);
  const markedDisks = (devices.data ?? []).filter((device) => device.osdEligible && device.present);
  const hasReadyHost = hosts.some((host) => !missingForCeph(host));

  const handleSubmit = (event: FormEvent) => {
    event.preventDefault();
    create.mutate(
      {
        storageControllerAgentId: controller || undefined,
        clusterNetwork: clusterNetwork.trim() || undefined,
        replicaCount: isSingleCopy ? 1 : 3,
      },
      { onError: (error) => toast.error(errorMessage(error, "Failed to create the Ceph cluster")) }
    );
  };

  return (
    <DialogForm
      onSubmit={handleSubmit}
      disabled={create.isPending}
      footer={
        <DialogSubmitFooter
          submitLabel="Create Cluster"
          pendingLabel="Creating…"
          isPending={create.isPending}
          disabled={!hasReadyHost}
          onCancel={onClose}
        />
      }
    >
      <p className="text-sm text-muted-foreground">
        Strato installs an SSH key that lets the cluster log in to these hosts as root.
      </p>
      <div>
        <WithInfo
          label="Hosts"
          info="Strato creates a Ceph cluster on this site's hosts and runs it. One host, the storage controller, sets it up and looks after it. Ceph takes only the disks that you mark for it under Storage → Devices."
        >
          <div className="text-sm font-medium">Hosts</div>
        </WithInfo>
        {agents.isLoading ? (
          <div className="mt-2 text-sm text-muted-foreground">Loading hosts…</div>
        ) : hosts.length === 0 ? (
          <div className="mt-2 text-sm text-muted-foreground">This site has no hosts yet.</div>
        ) : (
          <ul className="mt-2 divide-y rounded-md border">
            {hosts.map((host) => (
              <HostRow
                key={host.id}
                name={host.name}
                state={missingForCeph(host) ? "problem" : "ready"}
                detail={missingForCeph(host) ?? "Ready to run Ceph"}
              />
            ))}
          </ul>
        )}
      </div>
      {markedDisks.length > 0 && (
        <Note tone="warning">
          Ceph takes and erases the {markedDisks.length === 1 ? "disk that is" : `${markedDisks.length} disks that are`}{" "}
          already marked for it at this site:{" "}
          {markedDisks
            .map((disk) => `${disk.devicePath} on ${hosts.find((host) => host.id === disk.agentId)?.name ?? "a host"}`)
            .join(", ")}
          .
        </Note>
      )}
      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="ceph-controller" label="Storage controller">
          <NativeSelect
            id="ceph-controller"
            value={controller}
            onChange={(event) => setController(event.target.value)}
          >
            <option value="">Choose automatically</option>
            {hosts
              .filter((host) => !missingForCeph(host))
              .map((host) => (
                <option key={host.id} value={host.id}>
                  {host.name}
                </option>
              ))}
          </NativeSelect>
        </Field>
        <Field
          id="ceph-copies"
          label="Copies of everything"
          hint={
            isSingleCopy ? (
              <span className="text-warning">
                A disk that breaks takes the volumes of all projects with it.
              </span>
            ) : undefined
          }
          info={
            isSingleCopy
              ? "One host is enough. You can change to three copies later."
              : "Each on another host, so volumes need three hosts with a disk. One host can fail without anyone noticing."
          }
        >
          <NativeSelect
            id="ceph-copies"
            value={isSingleCopy ? "1" : "3"}
            onChange={(event) => setIsSingleCopy(event.target.value === "1")}
          >
            <option value="3">Three</option>
            <option value="1">One, without protection</option>
          </NativeSelect>
        </Field>
        <Field
          id="ceph-cluster-network"
          label="Replication network (optional)"
          hint="Can't be changed later."
          info="A separate network that the hosts share, for the copies that disks send each other."
        >
          <Input
            id="ceph-cluster-network"
            value={clusterNetwork}
            placeholder="10.20.0.0/24"
            onChange={(event) => setClusterNetwork(event.target.value)}
          />
        </Field>
      </div>
    </DialogForm>
  );
}

/** A cluster that Strato runs: how it is, and which hosts are part of it. */
export function ManagedCephClusterPanel({
  site,
  cluster,
  onClose,
}: {
  site: Site;
  cluster: CephCluster & { management: NonNullable<CephCluster["management"]> };
  onClose: () => void;
}) {
  const remove = useDeleteCephCluster(site.id);
  const updateController = useUpdateStorageController(site.id);
  const { management, status } = cluster;
  const isCreated = !!management.bootstrappedAt;
  const recovery = describeCephRecovery(status);
  // Only hosts with a monitor have the admin key of a cluster that exists.
  const otherHosts = management.hosts.filter(
    (host) =>
      !host.isStorageController &&
      !host.issue &&
      (!isCreated || (host.isMember && host.runsMonitor))
  );

  const handleRemove = async () => {
    if (
      !(await confirmAction({
        title: isCreated ? "Forget this Ceph cluster" : "Cancel this Ceph cluster",
        description: isCreated
          ? `Strato stops looking after the Ceph cluster of ${site.name}. Its daemons and its data stay on the hosts, and removing them is then up to you.`
          : `Strato stops creating a Ceph cluster at ${site.name}.`,
        confirmLabel: isCreated ? "Forget Cluster" : "Cancel Cluster",
      }))
    ) {
      return;
    }
    remove.mutate(isCreated, {
      onSuccess: () => toast.success(isCreated ? "Ceph cluster forgotten" : "Ceph cluster canceled"),
      onError: (error) => toast.error(errorMessage(error, "Failed to remove the Ceph cluster")),
    });
  };

  return (
    <div className="flex min-h-0 flex-1 flex-col gap-4">
      <div className="-mx-6 min-h-0 flex-1 space-y-4 overflow-y-auto px-6 py-1">
        <div className="flex items-start justify-between gap-3">
          <div className="min-w-0">
            <div className="font-mono text-xs break-all text-muted-foreground">{cluster.fsid}</div>
            <div className="mt-1 text-sm">
              {!isCreated
                ? "The cluster doesn't exist yet."
                : status?.osdCount === 0
                  ? "The cluster has no disks yet. Mark some for Ceph under Storage → Devices."
                  : describeCephCapacity(cluster.capacity)}
            </div>
          </div>
          {isCreated ? (
            <StatusBadge status={cluster.health} config={healthConfig} />
          ) : (
            <Badge variant="outline" className="bg-info/20 text-info border-info/30">
              Creating
            </Badge>
          )}
        </div>

        <ConvergenceFailureAlert conditions={management.conditions} />
        {management.conditions.phase && (
          <div className="flex items-center gap-2 text-sm text-muted-foreground">
            <Loader2 className="h-4 w-4 animate-spin" />
            Storage controller: {management.conditions.phase}…
          </div>
        )}
        {recovery && (
          <div className="flex items-center gap-2 text-sm text-muted-foreground">
            <Loader2 className="h-4 w-4 animate-spin" />
            {recovery}
          </div>
        )}
        {cluster.capacity.state === "full" && (
          <Note tone="destructive">
            A disk is full, so Ceph takes no writes at all and VMs with volumes here stand still. Add disks, or remove
            volumes that nobody needs.
          </Note>
        )}
        {cluster.capacity.state === "near_full" && (
          <Note tone="warning">
            The cluster is nearly full, so it takes no new volumes. Add disks before existing ones have no room left.
          </Note>
        )}
        {management.storageControllerIssue && (
          <Note tone="destructive">{management.storageControllerIssue}.</Note>
        )}
        {status?.checks.map((check) => (
          <Note key={check.code} tone={check.severity === "error" ? "destructive" : "warning"}>
            {check.summary} <span className="font-mono text-xs opacity-70">{check.code}</span>
          </Note>
        ))}
        {management.notices.map((notice) => (
          <Note key={notice} tone="muted">
            {notice}.
          </Note>
        ))}

        {status && (
          <dl className="grid grid-cols-2 gap-3 text-sm sm:grid-cols-4">
            <Fact label="Monitors in quorum" value={`${status.monQuorumCount} of ${status.monCount}`} />
            <Fact label="Disks up" value={`${status.osdUpCount} of ${status.osdCount}`} />
            {management.pool && (
              <>
                <Fact label="Stored in volumes" value={formatCapacity(management.pool.storedBytes)} />
                <Fact
                  label={
                    management.pool.replicaCount === 1
                      ? "Room left, with a single copy"
                      : `Room left, with ${management.pool.replicaCount} copies`
                  }
                  value={formatCapacity(management.pool.availableBytes)}
                />
              </>
            )}
            <Fact label="Monitor addresses" value={cluster.monEndpoints.join(", ")} mono full />
          </dl>
        )}

        <div>
          <div className="text-sm font-medium">Hosts</div>
          <ul className="mt-2 divide-y rounded-md border">
            {management.hosts.map((host) => (
              <HostRow
                key={host.agentId}
                name={host.name}
                roles={[
                  host.isStorageController && "Storage controller",
                  host.isMember && host.runsMonitor && "Monitor",
                ]}
                actions={<CephHostActions siteId={site.id} host={host} replicaCount={management.replicaCount} />}
                disks={host.disks.map((disk) => (
                  <DiskRow
                    key={disk.deviceId ?? `osd-${disk.osdId}`}
                    disk={disk}
                    actions={
                      <CephDiskActions
                        siteId={site.id}
                        host={host}
                        disk={disk}
                        replicaCount={management.replicaCount}
                      />
                    }
                  />
                ))}
                {...hostState(host, isCreated)}
              />
            ))}
          </ul>
        </div>

        <div className="grid items-start gap-4 sm:grid-cols-2">
          {isCreated && <CephCopies siteId={site.id} management={management} />}
          {isCreated && <CephUpgrade siteId={site.id} management={management} />}
          {otherHosts.length > 0 && (
            <Field
              id="ceph-other-controller"
              label={isCreated ? "Move the storage controller" : "Create it on another host"}
              info={
                isCreated
                  ? "To another host with a monitor. The cluster itself keeps running."
                  : "Strato then starts over on that host."
              }
            >
              <NativeSelect
                id="ceph-other-controller"
                value=""
                disabled={updateController.isPending}
                onChange={(event) =>
                  updateController.mutate(event.target.value, {
                    onError: (error) =>
                      toast.error(errorMessage(error, "Failed to change the storage controller")),
                  })
                }
              >
                <option value="">Choose a host…</option>
                {otherHosts.map((host) => (
                  <option key={host.agentId} value={host.agentId}>
                    {host.name}
                  </option>
                ))}
              </NativeSelect>
            </Field>
          )}
        </div>
      </div>
      <DialogFooter>
        <Button
          type="button"
          variant="ghost"
          className="text-destructive hover:text-destructive sm:mr-auto"
          onClick={handleRemove}
          disabled={remove.isPending}
        >
          <Trash2 className="h-4 w-4" />
          {isCreated ? "Forget Cluster" : "Cancel Cluster"}
        </Button>
        <Button type="button" variant="outline" onClick={onClose}>
          Close
        </Button>
      </DialogFooter>
    </div>
  );
}

type HostState = "ready" | "waiting" | "problem";

function hostState(host: CephClusterHost, isCreated: boolean): { state: HostState; detail: string } {
  if (host.departure) {
    const { isDone, isLost, remainingDaemons } = host.departure;
    if (isDone) return { state: "waiting", detail: "Taken out of the cluster" };
    if (isLost) return { state: "waiting", detail: "Being given up" };
    const left = remainingDaemons && ` · ${remainingDaemons} ${remainingDaemons === 1 ? "daemon" : "daemons"} left`;
    return { state: "waiting", detail: `Leaving the cluster${left || ""}` };
  }
  if (host.issue) return { state: "problem", detail: host.issue };
  if (host.isMember) {
    return { state: "ready", detail: host.disks.length ? "Part of the cluster" : "Part of the cluster, without disks" };
  }
  if (host.isAuthorized) return { state: "waiting", detail: "Joining the cluster" };
  if (isCreated) return { state: "waiting", detail: "Waiting for its agent" };
  return {
    state: "waiting",
    detail: host.isStorageController ? "Creates the cluster" : "Waiting for the cluster",
  };
}

const stateIcons = {
  ready: <CheckCircle2 className="h-4 w-4 shrink-0 text-success" />,
  waiting: <CircleDashed className="h-4 w-4 shrink-0 text-muted-foreground" />,
  problem: <CircleAlert className="h-4 w-4 shrink-0 text-warning" />,
};

function HostRow({
  name,
  roles = [],
  state,
  detail,
  disks = [],
  actions,
}: {
  name: string;
  roles?: (string | false)[];
  state: HostState;
  detail: string;
  disks?: React.ReactNode[];
  actions?: React.ReactNode;
}) {
  return (
    <li className="px-3 py-2 text-sm">
      <div className="flex items-start gap-3">
        <span className="mt-0.5">{stateIcons[state]}</span>
        <div className="min-w-0 flex-1">
          <span className="font-medium">{name}</span>
          <div className="break-words text-xs text-muted-foreground">{detail}</div>
        </div>
        {roles.map((role) => role && <Badge key={role} variant="secondary">{role}</Badge>)}
        {actions}
      </div>
      {disks.length > 0 && <ul className="mt-2 space-y-1 pl-7">{disks}</ul>}
    </li>
  );
}

const diskStates: Record<CephClusterDisk["state"], { label: string; className: string }> = {
  waiting: { label: "Being set up", className: "text-muted-foreground" },
  up: { label: "In use", className: "text-success" },
  down: { label: "Down", className: "text-destructive" },
  out: { label: "Holds no data", className: "text-warning" },
  leaving: { label: "Leaving", className: "text-warning" },
  replaceable: { label: "Waiting for a new disk", className: "text-warning" },
};

function DiskRow({ disk, actions }: { disk: CephClusterDisk; actions: React.ReactNode }) {
  const { label, className } = diskStates[disk.state];
  const details = [
    disk.model,
    disk.usedBytes === undefined
      ? formatCapacity(disk.sizeBytes)
      : `${formatCapacity(disk.usedBytes)} of ${formatCapacity(disk.sizeBytes)} used`,
    disk.osdId !== undefined && `OSD ${disk.osdId}`,
    !!disk.remainingGroups &&
      `${disk.remainingGroups} placement ${disk.remainingGroups === 1 ? "group" : "groups"} to move`,
  ].filter(Boolean);
  return (
    <li className="flex items-center gap-2 text-xs">
      <div className="min-w-0 flex-1">
        <div className="flex flex-wrap items-baseline gap-x-2">
          <span className="font-mono">
            {disk.devicePath ?? (disk.state === "replaceable" ? "Empty slot" : "Unknown disk")}
          </span>
          <span className="text-muted-foreground">{details.join(" · ")}</span>
          <span className={className}>{disk.issue ? "Can't be used" : label}</span>
        </div>
        {disk.issue && <div className="text-muted-foreground">{disk.issue}.</div>}
      </div>
      {actions}
    </li>
  );
}

const tones = {
  destructive: "border-destructive/30 bg-destructive/5 text-destructive",
  warning: "border-warning/30 bg-warning/5 text-foreground",
  muted: "bg-muted/40 text-muted-foreground",
};

function Note({ tone, children }: { tone: keyof typeof tones; children: React.ReactNode }) {
  return <div className={`rounded-md border p-3 text-sm ${tones[tone]}`}>{children}</div>;
}

function Fact({
  label,
  value,
  mono,
  full,
}: {
  label: string;
  value: string;
  mono?: boolean;
  full?: boolean;
}) {
  return (
    <div className={full ? "col-span-full" : undefined}>
      <dt className="text-xs text-muted-foreground">{label}</dt>
      <dd className={mono ? "break-all font-mono text-xs" : undefined}>{value}</dd>
    </div>
  );
}
