"use client";

import { formatDateTime } from "@/lib/format-time";

import { useMemo, useState } from "react";
import { Loader2, Trash2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Skeleton } from "@/components/ui/skeleton";
import { volumesApi } from "@/lib/api/volumes";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { usePermissions } from "@/lib/hooks/use-permissions";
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
  const [deleteTarget, setDeleteTarget] = useState<VolumeSnapshot | null>(null);
  const { isLoading: isDeleting, run } = useAcceptedMutation();
  const { permissions } = usePermissions(snapshots.filter((snapshot) => snapshot.id).map((snapshot) => ({
    key: `delete:${snapshot.id}`,
    action: "volume:snapshot",
    node: { type: "volume_snapshot" as const, id: snapshot.id! },
  })));

  const volumesById = useMemo(
    () => new Map(volumes.filter((v) => v.id).map((v) => [v.id!, v])),
    [volumes]
  );

  const handleDelete = async () => {
    if (!deleteTarget?.id || !deleteTarget.volumeId) return;
    // The row survives until the owning agent confirms the overlay is gone
    // (STR-150), so the toast names an accepted request rather than a
    // finished one and the watcher reports the outcome.
    await run({
      intentKey: JSON.stringify([
        "DELETE",
        `/api/volumes/${deleteTarget.volumeId}/snapshots/${deleteTarget.id}`,
        null,
      ]),
      request: (idempotencyKey) =>
        volumesApi.deleteSnapshot(
          deleteTarget.volumeId!, deleteTarget.id!, idempotencyKey
        ),
      watch: {
        snapshot: true,
        kind: "delete",
        resourceKind: "volume_snapshot",
        resourceName: deleteTarget.name,
      },
      errorMessage: "Failed to delete snapshot",
      successMessage: `Deleting snapshot ${deleteTarget.name}`,
      onSuccess: () => {
        setDeleteTarget(null);
        onRefresh?.();
      },
    });
  };

  if (isLoading) {
    return (
      <div className="space-y-2">
        {[...Array(3)].map((_, i) => (
          <Skeleton key={i} className="h-12 w-full bg-muted" />
        ))}
      </div>
    );
  }

  if (snapshots.length === 0) {
    return (
      <div className="text-center py-8 text-muted-foreground">
        No snapshots found. Snapshot a volume to get started.
      </div>
    );
  }

  // Every snapshot is deletable since STR-150: deletion is level-triggered and
  // the agent's teardown is idempotent, so there is no half-finished capture a
  // delete could interrupt. One already on its way out is the exception —
  // asking twice does nothing.
  const canDelete = (snapshot: VolumeSnapshot) => snapshot.status !== "deleting";

  return (
    <>
      <Table>
        <TableHeader className="bg-background">
          <TableRow className="border-border hover:bg-transparent">
            <TableHead className="text-muted-foreground font-medium">Name</TableHead>
            {showVolumeColumn && (
              <TableHead className="text-muted-foreground font-medium">
                Volume
              </TableHead>
            )}
            <TableHead className="text-muted-foreground font-medium">Status</TableHead>
            <TableHead className="text-muted-foreground font-medium">Size</TableHead>
            <TableHead className="text-muted-foreground font-medium">Created</TableHead>
            <TableHead className="text-muted-foreground font-medium text-right">
              Actions
            </TableHead>
          </TableRow>
        </TableHeader>
        <TableBody className="divide-y divide-border">
          {snapshots.map((snapshot) => {
            const volume = snapshot.volumeId
              ? volumesById.get(snapshot.volumeId)
              : undefined;
            return (
              <TableRow
                key={snapshot.id}
                className="border-border hover:bg-accent/60"
              >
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
                </TableCell>
                <TableCell className="text-right">
                  <Button
                    size="sm"
                    variant="ghost"
                    className="text-destructive hover:text-destructive hover:bg-destructive/10"
                    onClick={() => setDeleteTarget(snapshot)}
                    disabled={!canDelete(snapshot)}
                    aria-label={`Delete ${snapshot.name}`}
                    hidden={!permissions[`delete:${snapshot.id}`]}
                  >
                    <Trash2 className="h-4 w-4" />
                  </Button>
                </TableCell>
              </TableRow>
            );
          })}
        </TableBody>
      </Table>

      {/* Delete confirmation dialog */}
      <Dialog
        open={!!deleteTarget}
        onOpenChange={(open) => !open && setDeleteTarget(null)}
      >
        <DialogContent className="bg-card border-border text-foreground">
          <DialogHeader>
            <DialogTitle>Delete snapshot {deleteTarget?.name}?</DialogTitle>
            <DialogDescription className="text-muted-foreground">
              This will permanently delete the snapshot. This action cannot be
              undone.
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button
              variant="outline"
              onClick={() => setDeleteTarget(null)}
              className="border-input text-foreground/80 hover:bg-accent"
              disabled={isDeleting}
            >
              Cancel
            </Button>
            <Button
              variant="destructive"
              onClick={handleDelete}
              disabled={isDeleting}
            >
              {isDeleting ? (
                <Loader2 className="h-4 w-4 animate-spin" />
              ) : (
                <Trash2 className="h-4 w-4" />
              )}
              Delete
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}
