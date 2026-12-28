"use client";

import { useState, type FormEvent } from "react";
import { Loader2, MoreHorizontal } from "lucide-react";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { Field } from "@/components/ui/field";
import { WithInfo } from "@/components/ui/info-tip";
import { Input } from "@/components/ui/input";
import { useCephClusterOperation, type CephClusterOperation } from "@/lib/hooks/use-ceph-storage";
import { formatCapacity } from "@/lib/format-bytes";
import { errorMessage } from "@/lib/errors";
import { confirmAction } from "@/providers/confirmation-provider";
import type { CephCluster, CephClusterDisk, CephClusterHost } from "@/types/api";

interface Action {
  label: string;
  operation: CephClusterOperation;
  /** Asked first when the action moves or gives up data. */
  confirmation?: { title: string; description: string; confirmLabel: string };
}

function useRun(siteId: string) {
  const { mutate, isPending } = useCephClusterOperation(siteId);
  const run = async ({ operation, confirmation }: Omit<Action, "label">) => {
    if (confirmation && !(await confirmAction(confirmation))) return;
    mutate(operation, {
      onError: (error) => toast.error(errorMessage(error, "Failed to change the Ceph cluster")),
    });
  };
  return { run, isPending };
}

function ActionsMenu({ siteId, label, actions }: { siteId: string; label: string; actions: Action[] }) {
  const { run, isPending } = useRun(siteId);
  if (actions.length === 0) return null;
  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <Button type="button" variant="ghost" size="icon" className="h-6 w-6" aria-label={label} disabled={isPending}>
          {isPending ? <Loader2 className="h-4 w-4 animate-spin" /> : <MoreHorizontal className="h-4 w-4" />}
        </Button>
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end">
        {actions.map((action) => (
          <DropdownMenuItem key={action.label} onSelect={() => void run(action)}>
            {action.label}
          </DropdownMenuItem>
        ))}
      </DropdownMenuContent>
    </DropdownMenu>
  );
}

function hostActions(host: CephClusterHost, replicaCount: number): Action[] {
  const { agentId, name } = host;
  // Nothing could bring back what only its disks hold.
  const givingUp = replicaCount === 1 && host.disks.some((disk) => disk.osdId !== undefined) ? [] : [giveUp(host)];
  if (host.departure) {
    const keep: Action = {
      label: host.departure.isDone ? "Let It In Again" : "Keep Host",
      operation: { kind: "keepHost", agentId },
    };
    // It may break while it is being emptied.
    return host.departure.isDone || host.departure.isLost || host.isOnline ? [keep] : [keep, ...givingUp];
  }
  if (!(host.isMember || host.isAuthorized) || host.isStorageController) return [];
  if (!host.isOnline) return givingUp;
  return [
    {
      label: "Take Host Out…",
      operation: { kind: "removeHost", agentId, isLost: false },
      confirmation: {
        title: `Take ${name} out of the cluster`,
        description:
          `Ceph moves everything on ${name} to the other hosts, which can take hours, and then erases its disks ` +
          "in the cluster. Volumes stay usable, and you can call it off until then. VMs on the host aren't affected.",
        confirmLabel: "Take Host Out",
      },
    },
  ];
}

function giveUp({ agentId, name }: CephClusterHost): Action {
  return {
    label: "Give Up Lost Host…",
    operation: { kind: "removeHost", agentId, isLost: true },
    confirmation: {
      title: `Give up ${name}`,
      description:
        `Only do this if ${name} is broken for good. Ceph forgets the host and its disks, and makes new copies of ` +
        "their data from the other hosts. If the host comes back, its Ceph disks have to be erased by hand before " +
        "it can join again.",
      confirmLabel: "Give Up Host",
    },
  };
}

function diskActions(disk: CephClusterDisk, host: CephClusterHost, replicaCount: number): Action[] {
  const { osdId } = disk;
  if (osdId === undefined || host.departure) return [];
  const name = `${disk.devicePath ?? `OSD ${osdId}`} of ${host.name}`;
  const remove = (isReplaced: boolean): CephClusterOperation => ({ kind: "removeDisk", osdId, isReplaced });
  const next =
    "Once a new disk is in the host, mark it for Ceph under Storage → Devices. It takes over the old one's number.";
  switch (disk.state) {
    case "waiting":
      return [];
    case "leaving":
      return [{ label: "Keep Disk", operation: { kind: "keepDisk", osdId } }];
    case "replaceable":
      return [{ label: "Don't Replace It", operation: remove(false) }];
    case "down":
      // There is no other copy to replace it from.
      if (replicaCount === 1) return [];
      return [
        {
          label: "Replace Disk…",
          operation: remove(true),
          confirmation: {
            title: "Replace a broken disk",
            description:
              `Strato gives up ${name}. Ceph makes new copies of its data from the other disks. The disk isn't ` +
              `erased, because nothing can be written to it. ${next}`,
            confirmLabel: "Replace Disk",
          },
        },
        {
          label: "Remove Disk…",
          operation: remove(false),
          confirmation: {
            title: "Remove a broken disk",
            description:
              `Strato gives up ${name} without a new disk in its place. Ceph makes new copies of its data from the ` +
              "other disks. The disk isn't erased.",
            confirmLabel: "Remove Disk",
          },
        },
      ];
    default: {
      const moves =
        `Ceph moves everything on ${name} to other disks, which can take hours, and then erases it. Volumes stay ` +
        "usable, and you can call it off until then.";
      return [
        {
          label: "Replace Disk…",
          operation: remove(true),
          confirmation: {
            title: "Replace a disk",
            description: `${moves} ${next}`,
            confirmLabel: "Replace Disk",
          },
        },
        {
          label: "Remove Disk…",
          operation: remove(false),
          confirmation: { title: "Remove a disk", description: moves, confirmLabel: "Remove Disk" },
        },
      ];
    }
  }
}

export function CephHostActions({
  siteId,
  host,
  replicaCount,
}: {
  siteId: string;
  host: CephClusterHost;
  replicaCount: number;
}) {
  return <ActionsMenu siteId={siteId} label={`Actions for ${host.name}`} actions={hostActions(host, replicaCount)} />;
}

export function CephDiskActions({
  siteId,
  host,
  disk,
  replicaCount,
}: {
  siteId: string;
  host: CephClusterHost;
  disk: CephClusterDisk;
  replicaCount: number;
}) {
  return (
    <ActionsMenu
      siteId={siteId}
      label={`Actions for OSD ${disk.osdId} of ${host.name}`}
      actions={diskActions(disk, host, replicaCount)}
    />
  );
}

/** What Ceph is copying or moving, or undefined while everything is in its place. */
export function describeCephRecovery(status: CephCluster["status"]): string | undefined {
  const recovery = status?.recovery;
  if (!recovery) return undefined;
  const share = (copies: number) => {
    const percent = (copies / Math.max(recovery.totalCopies, 1)) * 100;
    return percent < 0.1 ? "less than 0.1%" : `${percent.toFixed(1)}%`;
  };
  const parts = [
    recovery.missingCopies > 0 && `${share(recovery.missingCopies)} of all copies are missing and being made anew`,
    recovery.misplacedCopies > 0 && `${share(recovery.misplacedCopies)} of all copies are moving to other disks`,
    recovery.bytesPerSecond > 0 && `${formatCapacity(recovery.bytesPerSecond)}/s`,
  ].filter(Boolean);
  return parts.length ? parts.join(" · ") : undefined;
}

/** The way from one copy of everything to three, once there are hosts for them. */
export function CephCopies({
  siteId,
  management,
}: {
  siteId: string;
  management: NonNullable<CephCluster["management"]>;
}) {
  const { run, isPending } = useRun(siteId);
  if (management.replicaCount !== 1) return null;
  const hosts = management.hosts.filter((host) => host.disks.some((disk) => disk.state === "up")).length;
  return (
    <div className="space-y-2">
      <WithInfo
        label="Copies of everything"
        info="With three copies, one host can fail without anyone noticing."
      >
        <div className="text-sm font-medium">Copies of everything</div>
      </WithInfo>
      <Button
        type="button"
        variant="outline"
        disabled={isPending || hosts < 3}
        onClick={() =>
          void run({
            operation: { kind: "keepThreeCopies" },
            confirmation: {
              title: "Keep three copies",
              description:
                "Ceph copies everything to two more hosts, which can take hours. Volumes stay usable. They then " +
                "take three times the space, and the cluster can't go back to one copy.",
              confirmLabel: "Keep Three Copies",
            },
          })
        }
      >
        Keep Three Copies…
      </Button>
      {hosts < 3 && (
        <p className="text-xs text-muted-foreground">
          Needs three hosts with a disk in the cluster. There {hosts === 1 ? "is 1" : `are ${hosts}`} now.
        </p>
      )}
    </div>
  );
}

/** Ceph's version, and the way to another one. */
export function CephUpgrade({
  siteId,
  management,
}: {
  siteId: string;
  management: NonNullable<CephCluster["management"]>;
}) {
  const { run, isPending } = useRun(siteId);
  const [image, setImage] = useState("");
  const { upgrade } = management;

  if (upgrade) {
    return (
      <div className="space-y-2 rounded-md border p-3 text-sm">
        <div className="flex items-start gap-2">
          {!upgrade.error && <Loader2 className="mt-0.5 h-4 w-4 shrink-0 animate-spin" />}
          <div className="min-w-0">
            <div>
              {upgrade.error ? "The upgrade stopped" : "Ceph is being upgraded"}
              {upgrade.progress && ` · ${upgrade.progress}`}
            </div>
            <div className="break-all font-mono text-xs text-muted-foreground">{upgrade.containerImage}</div>
            {(upgrade.error ?? upgrade.message) && (
              <div className={upgrade.error ? "text-xs text-destructive" : "text-xs text-muted-foreground"}>
                {upgrade.error ?? upgrade.message}
              </div>
            )}
          </div>
        </div>
        <div className="flex gap-2">
          {upgrade.error && (
            <Button
              type="button"
              size="sm"
              variant="outline"
              disabled={isPending}
              onClick={() => void run({ operation: { kind: "upgrade", containerImage: upgrade.containerImage } })}
            >
              Try Again
            </Button>
          )}
          <Button
            type="button"
            size="sm"
            variant="outline"
            disabled={isPending}
            onClick={() =>
              void run({
                operation: { kind: "stopUpgrade" },
                confirmation: {
                  title: "Stop the upgrade",
                  description:
                    "Daemons that already changed keep their new version. Ceph runs with two versions, but isn't " +
                    "meant to for long, so finish the upgrade later.",
                  confirmLabel: "Stop Upgrade",
                },
              })
            }
          >
            Stop Upgrade
          </Button>
        </div>
      </div>
    );
  }

  const wanted = image.trim();
  const submit = (event: FormEvent) => {
    event.preventDefault();
    void run({
      operation: { kind: "upgrade", containerImage: wanted },
      confirmation: {
        title: "Upgrade Ceph",
        description:
          `Ceph restarts its daemons one after another with ${wanted}. Volumes stay usable. There is no way back to ` +
          "an older version of Ceph, so check its release notes first.",
        confirmLabel: "Upgrade Ceph",
      },
    });
  };
  return (
    <form onSubmit={submit}>
      <Field
        id="ceph-upgrade-image"
        label="Upgrade Ceph"
        hint={`To another image. The cluster runs ${management.version ?? management.containerImage}.`}
      >
        <div className="flex gap-2">
          <Input
            id="ceph-upgrade-image"
            value={image}
            placeholder={management.containerImage}
            onChange={(event) => setImage(event.target.value)}
          />
          <Button
            type="submit"
            variant="outline"
            disabled={isPending || !wanted || wanted === management.containerImage}
          >
            Upgrade
          </Button>
        </div>
      </Field>
    </form>
  );
}
