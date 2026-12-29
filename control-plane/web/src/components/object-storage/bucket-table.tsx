"use client";

import { useState } from "react";
import { Eraser, Pencil, Trash2 } from "lucide-react";
import { toast } from "sonner";

import {
  LabelBadges,
  MetadataRowAction,
  metadataTargets,
  useLabelSelection,
} from "@/components/metadata";
import { AccessAction } from "@/components/policies";
import { Badge } from "@/components/ui/badge";
import { CopyButton } from "@/components/ui/copy-button";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { bucketsApi, type Bucket } from "@/lib/api/object-storage";
import { errorMessage } from "@/lib/errors";
import { formatMemory } from "@/lib/format-bytes";
import { formatRelative } from "@/lib/format-time";
import { usePermissions } from "@/lib/hooks";
import { confirmAction } from "@/providers/confirmation-provider";
import type { Site } from "@/types/api";
import { ObjectStorageStatus } from "./status-badge";

const days = (count: number) => (count === 1 ? "a day" : `${count} days`);

/** What happens to objects by themselves, in a few words. */
export function describeExpiration({ expirationDays, noncurrentExpirationDays }: Bucket): string {
  const parts = [];
  if (expirationDays) parts.push(`after ${days(expirationDays)}`);
  if (noncurrentExpirationDays) parts.push(`old versions after ${days(noncurrentExpirationDays)}`);
  const text = parts.join(", ");
  return text ? text[0].toUpperCase() + text.slice(1) : "Never";
}

export function BucketTable({
  buckets,
  allItems,
  sites,
  isLoading,
  emptyMessage,
  onEdit,
  onEmpty,
  onChanged,
}: {
  buckets: Bucket[];
  /** The whole filtered list, when `buckets` is one page of it. */
  allItems?: Bucket[];
  sites: Site[];
  isLoading: boolean;
  emptyMessage: string;
  onEdit: (bucket: Bucket) => void;
  onEmpty: (bucket: Bucket) => void;
  onChanged: () => void;
}) {
  const [busyId, setBusyId] = useState<string | null>(null);
  const { permissions } = usePermissions(
    buckets.flatMap(({ id }) =>
      (["update", "empty", "delete"] as const).map((verb) => ({
        key: `${verb}:${id}`,
        action: `bucket:${verb}`,
        node: { type: "bucket" as const, id },
      }))
    )
  );
  const selection = useLabelSelection(buckets, metadataTargets.bucket, allItems);

  const remove = async (bucket: Bucket) => {
    const confirmed = await confirmAction({
      title: "Delete bucket",
      description: `Delete ${bucket.name}? A bucket that still holds objects stays.`,
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    setBusyId(bucket.id);
    try {
      await bucketsApi.delete(bucket.id);
      toast.success(`Deleting ${bucket.name}`);
      onChanged();
    } catch (error) {
      toast.error(errorMessage(error, "Failed to delete bucket"));
    } finally {
      setBusyId(null);
    }
  };

  return (
    <ResourceTable
      selection={selection.table}
      columns={[
        "Name",
        "Site",
        "Status",
        { label: "Size", align: "right" },
        { label: "Objects", align: "right" },
        "Settings",
        "Objects Expire",
      ]}
      isLoading={isLoading}
      isEmpty={buckets.length === 0}
      emptyMessage={emptyMessage}
    >
      {buckets.map((bucket) => {
        const deleting = bucket.status === "deleting";
        const busy = busyId === bucket.id;
        return (
          <TableRow key={bucket.id}>
            {selection.cell(bucket)}
            <TableCell className="font-medium">
              {bucket.name}
              <LabelBadges labels={bucket.labels} />
            </TableCell>
            <TableCell className="text-foreground/80">
              {sites.find((site) => site.id === bucket.siteId)?.name ?? "—"}
            </TableCell>
            <TableCell>
              <ObjectStorageStatus item={bucket} notes={[bucket.deletionError, bucket.emptyingError]} />
              {bucket.isEmptying && <p className="mt-1 text-xs text-info">Emptying…</p>}
            </TableCell>
            <TableCell
              className="text-right tabular-nums"
              title={bucket.usage ? `Measured ${formatRelative(bucket.usage.measuredAt)}` : undefined}
            >
              {bucket.usage ? formatMemory(bucket.usage.bytes) : "—"}
            </TableCell>
            <TableCell className="text-right tabular-nums">
              {bucket.usage?.objects.toLocaleString() ?? "—"}
            </TableCell>
            <TableCell>
              <div className="flex flex-wrap items-center gap-1">
                {bucket.versioning && <Badge variant="outline">Versioning</Badge>}
                {bucket.objectLock && <Badge variant="outline">Object lock</Badge>}
                {bucket.publicRead && (
                  <Badge variant="outline" className="border-warning/30 bg-warning/20 text-warning">
                    Public
                  </Badge>
                )}
                {bucket.publicUrl && (
                  <CopyButton
                    value={bucket.publicUrl}
                    label={`Copy public URL of ${bucket.name}`}
                    toastMessage="Public URL copied to clipboard"
                    variant="ghost"
                    size="sm"
                  />
                )}
                {!bucket.versioning && !bucket.publicRead && (
                  <span className="text-muted-foreground">—</span>
                )}
              </div>
            </TableCell>
            <TableCell className="text-foreground/80">{describeExpiration(bucket)}</TableCell>
            <TableCell className="text-right">
              <MetadataRowAction target={metadataTargets.bucket(bucket)} />
              <AccessAction type="bucket" id={bucket.id} name={bucket.name} />
              {permissions[`update:${bucket.id}`] && (
                <RowAction
                  icon={Pencil}
                  label={`Edit ${bucket.name}`}
                  title={deleting ? "Being deleted" : "Edit bucket"}
                  disabled={deleting}
                  onClick={() => onEdit(bucket)}
                />
              )}
              {permissions[`empty:${bucket.id}`] && (
                <RowAction
                  icon={Eraser}
                  destructive
                  label={`Empty ${bucket.name}`}
                  title={
                    deleting
                      ? "Being deleted"
                      : bucket.isEmptying
                        ? "Being emptied"
                        : "Delete everything in the bucket"
                  }
                  disabled={deleting || bucket.isEmptying}
                  onClick={() => onEmpty(bucket)}
                />
              )}
              {permissions[`delete:${bucket.id}`] && (
                <RowAction
                  icon={Trash2}
                  destructive
                  label={`Delete ${bucket.name}`}
                  title={deleting ? "Being deleted" : "Delete bucket"}
                  disabled={deleting}
                  busy={busy}
                  onClick={() => void remove(bucket)}
                />
              )}
            </TableCell>
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
