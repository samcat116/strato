"use client";

import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { formatDateTime } from "@/lib/format-time";

import { useMemo } from "react";
import { Trash2 } from "lucide-react";
import { TableCell, TableRow } from "@/components/ui/table";
import { volumesApi } from "@/lib/api/volumes";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { confirmAction } from "@/providers/confirmation-provider";
import type { Volume, VolumeSnapshot } from "@/types/api";
import { SnapshotStatusBadge } from "./snapshot-status-badge";

interface SnapshotTableProps {
  snapshots: VolumeSnapshot[];
  volumes: Volume[];
  isLoading?: boolean;
  onRefresh?: () => void;
  /** Hide the Volume column when the table is scoped to a single volume. */
  showVolumeColumn?: boolean;
}

export function SnapshotTable({
  snapshots,
  volumes,
  isLoading,
  onRefresh,
  showVolumeColumn = true,
}: SnapshotTableProps) {
  const { busyKey, run } = useAcceptedMutation();
  const { permissions } = usePermissions(snapshots.filter((snapshot) => snapshot.id).map((snapshot) => ({
    key: `delete:${snapshot.id}`,
    action: "volume:snapshot",
    node: { type: "volume_snapshot" as const, id: snapshot.id! },
  })));

  const volumesById = useMemo(
    () => new Map(volumes.filter((v) => v.id).map((v) => [v.id!, v])),
    [volumes]
  );

  const handleDelete = async (snapshot: VolumeSnapshot) => {
    const { id, volumeId, name } = snapshot;
    if (!id || !volumeId) return;
    const confirmed = await confirmAction({
      title: `Delete snapshot ${name}?`,
      description: "This permanently deletes the snapshot and can't be undone.",
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    // The row survives until the owning agent confirms the overlay is gone
    // (STR-150), so the toast names an accepted request rather than a
    // finished one and the watcher reports the outcome.
    await run({
      intentKey: JSON.stringify([
        "DELETE",
        `/api/volumes/${volumeId}/snapshots/${id}`,
        null,
      ]),
      request: (idempotencyKey) =>
        volumesApi.deleteSnapshot(volumeId, id, idempotencyKey),
      watch: {
        snapshot: true,
        kind: "delete",
        resourceKind: "volume_snapshot",
        resourceName: name,
      },
      errorMessage: "Failed to delete snapshot",
      successMessage: `Deleting snapshot ${name}`,
      onSuccess: () => onRefresh?.(),
      busyKey: id,
    });
  };

  // Every snapshot is deletable since STR-150: deletion is level-triggered and
  // the agent's teardown is idempotent, so there is no half-finished capture a
  // delete could interrupt. One already on its way out is the exception —
  // asking twice does nothing.
  const canDelete = (snapshot: VolumeSnapshot) => snapshot.status !== "deleting";

  return (
    <ResourceTable
      columns={[
        "Name",
        showVolumeColumn && "Volume",
        "Status",
        "Size",
        "Created",
      ]}
      isLoading={isLoading}
      isEmpty={snapshots.length === 0}
      emptyMessage="No snapshots found. Snapshot a volume to get started."
    >
      {snapshots.map((snapshot) => {
        const volume = snapshot.volumeId
          ? volumesById.get(snapshot.volumeId)
          : undefined;
        return (
          <TableRow key={snapshot.id}>
            <TableCell>
              <span className="font-medium text-foreground">
                {snapshot.name}
              </span>
              {snapshot.description && (
                <p className="text-sm text-muted-foreground truncate max-w-xs">
                  {snapshot.description}
                </p>
              )}
              {snapshot.status === "error" && snapshot.errorMessage && (
                <p className="text-sm text-destructive truncate max-w-xs">
                  {snapshot.errorMessage}
                </p>
              )}
            </TableCell>
            {showVolumeColumn && (
              <TableCell className="text-foreground/80">
                {volume?.name ?? (
                  <span className="text-muted-foreground font-mono text-sm">
                    {snapshot.volumeId ?? "—"}
                  </span>
                )}
              </TableCell>
            )}
            <TableCell>
              <SnapshotStatusBadge status={snapshot.status} />
            </TableCell>
            <TableCell className="text-foreground/80">
              {snapshot.sizeFormatted}
            </TableCell>
            <TableCell className="text-foreground/80">
              {snapshot.createdAt
                ? formatDateTime(snapshot.createdAt)
                : "—"}
              {snapshot.expiresAt && (
                <p className="text-sm text-muted-foreground">
                  Kept until {formatDateTime(snapshot.expiresAt)}
                </p>
              )}
            </TableCell>
            <TableCell className="text-right">
              {permissions[`delete:${snapshot.id}`] && (
                <RowAction
                  icon={Trash2}
                  label={`Delete ${snapshot.name}`}
                  title="Delete"
                  onClick={() => handleDelete(snapshot)}
                  destructive
                  // One request at a time: a second one started meanwhile
                  // would be dropped as a repeat of the first.
                  disabled={!canDelete(snapshot) || busyKey !== null}
                  busy={busyKey === snapshot.id}
                />
              )}
            </TableCell>
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
