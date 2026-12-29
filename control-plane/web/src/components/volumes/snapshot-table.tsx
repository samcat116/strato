"use client";

import { AccessAction } from "@/components/policies";
import { RowAction } from "@/components/ui/row-action";
import {
  LabelBadges,
  MetadataRowAction,
  metadataTargets,
  useLabelSelection,
} from "@/components/metadata";
import { ResourceTable } from "@/components/ui/resource-table";
import { formatDateTime } from "@/lib/format-time";

import { useMemo } from "react";
import { CloudUpload, RotateCcw, Trash2 } from "lucide-react";
import { TableCell, TableRow } from "@/components/ui/table";
import { volumesApi } from "@/lib/api/volumes";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { confirmAction } from "@/providers/confirmation-provider";
import type { Volume, VolumeSnapshot } from "@/types/api";
import { SnapshotStatusBadge } from "./snapshot-status-badge";

function exportState(snapshot: VolumeSnapshot): string {
  if (snapshot.exportedAt) return "In object storage";
  return snapshot.conditions?.degraded ? "Export failed" : "Exporting…";
}

interface SnapshotTableProps {
  snapshots: VolumeSnapshot[];
  /** The whole filtered list, when `snapshots` is one page of it. */
  allItems?: VolumeSnapshot[];
  volumes: Volume[];
  isLoading?: boolean;
  onRefresh?: () => void;
  /** Hide the Volume column when the table is scoped to a single volume. */
  showVolumeColumn?: boolean;
}

export function SnapshotTable({
  snapshots,
  allItems,
  volumes,
  isLoading,
  onRefresh,
  showVolumeColumn = true,
}: SnapshotTableProps) {
  const { busyKey, run } = useAcceptedMutation();
  const { permissions } = usePermissions([
    ...snapshots.filter((snapshot) => snapshot.id).map((snapshot) => ({
      key: `delete:${snapshot.id}`,
      action: "volume:snapshot",
      node: { type: "volume_snapshot" as const, id: snapshot.id! },
    })),
    // Restoring overwrites the volume and exporting copies its data elsewhere,
    // so the volume decides who may do them.
    ...[...new Set(snapshots.flatMap((snapshot) => snapshot.volumeId ?? []))].flatMap((id) =>
      ["restore", "export"].map((verb) => ({
        key: `${verb}:${id}`,
        action: `volume:${verb}`,
        node: { type: "volume" as const, id },
      }))
    ),
  ]);

  const volumesById = useMemo(
    () => new Map(volumes.filter((v) => v.id).map((v) => [v.id!, v])),
    [volumes]
  );

  const handleRestore = async (snapshot: VolumeSnapshot) => {
    const { id, volumeId, name } = snapshot;
    if (!id || !volumeId) return;
    const volume = volumesById.get(volumeId);
    const volumeName = volume?.name ?? "the volume";
    const confirmed = await confirmAction({
      title: `Restore ${volumeName} from ${name}?`,
      description:
        `Everything written to ${volumeName} since this snapshot is lost. To keep it, take another snapshot first.` +
        (volume?.vmId ? " The VM that uses the volume must be shut down, and can start again when the restore is done." : ""),
      confirmLabel: "Restore",
    });
    if (!confirmed) return;
    await run({
      intentKey: JSON.stringify(["POST", `/api/volumes/${volumeId}/snapshots/${id}/restore`, null]),
      request: (idempotencyKey) => volumesApi.restoreSnapshot(volumeId, id, idempotencyKey),
      watch: { kind: "restore", resourceKind: "volume", resourceName: volumeName },
      errorMessage: "Failed to restore snapshot",
      successMessage: `Restoring ${volumeName} from ${name}`,
      onSuccess: () => onRefresh?.(),
      busyKey: `restore:${id}`,
    });
  };

  const handleExport = async (snapshot: VolumeSnapshot) => {
    const { id, volumeId, name } = snapshot;
    if (!id || !volumeId) return;
    await run({
      intentKey: JSON.stringify(["POST", `/api/volumes/${volumeId}/snapshots/${id}/export`, null]),
      request: (idempotencyKey) => volumesApi.exportSnapshot(volumeId, id, idempotencyKey),
      watch: { kind: "snapshot_export", resourceKind: "volume_snapshot", resourceName: name },
      errorMessage: "Failed to export snapshot",
      successMessage: `Copying ${name} to object storage`,
      onSuccess: () => onRefresh?.(),
      busyKey: `export:${id}`,
    });
  };

  const handleDelete = async (snapshot: VolumeSnapshot) => {
    const { id, volumeId, name } = snapshot;
    if (!id || !volumeId) return;
    const confirmed = await confirmAction({
      title: `Delete snapshot ${name}?`,
      description: snapshot.exportDesired
        ? "This permanently deletes the snapshot and its copy in object storage, and can't be undone."
        : "This permanently deletes the snapshot and can't be undone.",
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

  const selection = useLabelSelection(snapshots, metadataTargets.volumeSnapshot, allItems);

  return (
    <ResourceTable
      selection={selection.table}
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
            {selection.cell(snapshot)}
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
              <LabelBadges labels={snapshot.labels} />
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
              {snapshot.exportDesired && (
                <p className="mt-1 text-xs text-muted-foreground">
                  {exportState(snapshot)}
                </p>
              )}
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
              <MetadataRowAction target={metadataTargets.volumeSnapshot(snapshot)} />
              <AccessAction type="volume_snapshot" id={snapshot.id} name={snapshot.name} />
              {permissions[`restore:${snapshot.volumeId}`] && (
                <RowAction
                  icon={RotateCcw}
                  label={`Restore ${snapshot.name}`}
                  title="Restore"
                  onClick={() => handleRestore(snapshot)}
                  disabled={snapshot.status !== "available" || busyKey !== null}
                  busy={busyKey === `restore:${snapshot.id}`}
                />
              )}
              {permissions[`export:${snapshot.volumeId}`] && !snapshot.exportedAt && (
                <RowAction
                  icon={CloudUpload}
                  label={`Export ${snapshot.name}`}
                  title="Copy to object storage"
                  onClick={() => handleExport(snapshot)}
                  disabled={
                    snapshot.status !== "available" ||
                    (snapshot.exportDesired && !snapshot.conditions?.degraded) ||
                    busyKey !== null
                  }
                  busy={busyKey === `export:${snapshot.id}`}
                />
              )}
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
