"use client";

import { useMemo } from "react";
import Link from "next/link";
import { LabelBadges, metadataTargets, useLabelSelection } from "@/components/metadata";
import { ResourceTable } from "@/components/ui/resource-table";
import { AccessAction } from "@/components/policies";
import { TableCell, TableRow } from "@/components/ui/table";
import { VolumeStatusBadge } from "./volume-status-badge";
import { VolumeSize } from "./volume-size";
import { VolumeIOLimitsSummary } from "./volume-io-limits-summary";
import { VolumeActions } from "./volume-actions";
import { usePermissions } from "@/lib/hooks/use-permissions";
import type { ActionCheckItem, VM, Volume } from "@/types/api";

interface VolumeTableProps {
  volumes: Volume[];
  /** The whole filtered list, when `volumes` is one page of it. */
  allItems?: Volume[];
  vms: VM[];
  isLoading?: boolean;
  onRefresh?: () => void;
}

export function VolumeTable({
  volumes,
  allItems,
  vms,
  isLoading,
  onRefresh,
}: VolumeTableProps) {
  const actionChecks = [
    ["attach", "volume:attach"],
    ["detach", "volume:detach"],
    ["resize", "volume:update"],
    ["snapshot", "volume:snapshot"],
    ["clone", "volume:clone"],
    ["delete", "volume:delete"],
  ] as const;
  const { permissions } = usePermissions(volumes.flatMap((volume): ActionCheckItem[] =>
    volume.id ? actionChecks.map(([key, action]) => ({ key: `${volume.id}:${key}`, action, node: { type: "volume", id: volume.id! } })) : []
  ));
  const vmsById = useMemo(
    () => new Map(vms.map((vm) => [vm.id, vm])),
    [vms]
  );

  const selection = useLabelSelection(volumes, metadataTargets.volume, allItems);

  return (
    <ResourceTable
      selection={selection.table}
      columns={["Name", "Status", "Type", "Size", "Attached To"]}
      isLoading={isLoading}
      isEmpty={volumes.length === 0}
      emptyMessage="No volumes found. Create one to get started."
    >
      {volumes.map((volume) => {
        const attachedVM = volume.vmId ? vmsById.get(volume.vmId) : undefined;
        return (
          <TableRow key={volume.id}>
            {selection.cell(volume)}
            <TableCell>
              <span className="font-medium text-foreground">{volume.name}</span>
              {volume.description && (
                <p className="text-sm text-muted-foreground truncate max-w-xs">
                  {volume.description}
                </p>
              )}
              {volume.status === "error" && volume.errorMessage && (
                <p className="text-sm text-destructive truncate max-w-xs">
                  {volume.errorMessage}
                </p>
              )}
              <LabelBadges labels={volume.labels} />
            </TableCell>
            <TableCell>
              <VolumeStatusBadge status={volume.status} volumeId={volume.id} />
            </TableCell>
            <TableCell className="text-foreground/80">
              {volume.volumeType}
              <span className="text-muted-foreground"> · {volume.format}</span>
              <p className="text-xs text-muted-foreground">
                Block: {volume.blockMode}
                {volume.appliedBlockPolicy?.active && (
                  <>
                    {" · "}
                    {volume.appliedBlockPolicy.cacheMode ?? "default cache"}
                    {volume.appliedBlockPolicy.ioMode
                      ? `/${volume.appliedBlockPolicy.ioMode}`
                      : ""}
                    {volume.appliedBlockPolicy.queueCount
                      ? ` · ${volume.appliedBlockPolicy.queueCount} queues`
                      : ""}
                  </>
                )}
              </p>
              {volume.appliedBlockPolicy?.fallbackReason && (
                <p
                  className="max-w-xs text-xs text-warning"
                  title={volume.appliedBlockPolicy.fallbackReason}
                >
                  {volume.appliedBlockPolicy.fallbackReason}
                </p>
              )}
            </TableCell>
            <TableCell className="text-foreground/80">
              <VolumeSize volume={volume} />
              <VolumeIOLimitsSummary volume={volume} />
            </TableCell>
            <TableCell>
              {attachedVM ? (
                <Link
                  href={`/vms/${attachedVM.id}`}
                  className="text-info hover:text-info hover:underline"
                >
                  {attachedVM.name}
                  {volume.deviceName && (
                    <span className="text-muted-foreground">
                      {" "}
                      ({volume.deviceName})
                    </span>
                  )}
                </Link>
              ) : volume.vmId ? (
                <span className="text-foreground/80 font-mono text-sm">
                  {volume.vmId}
                </span>
              ) : (
                <span className="text-muted-foreground">—</span>
              )}
            </TableCell>
            <TableCell className="text-right">
              <div className="flex items-center justify-end gap-1">
                <AccessAction type="volume" id={volume.id} name={volume.name} />
                <VolumeActions volume={volume} onActionComplete={onRefresh} allowedActions={Object.fromEntries(actionChecks.map(([key]) => [key, permissions[`${volume.id}:${key}`]]))} />
              </div>
            </TableCell>
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
