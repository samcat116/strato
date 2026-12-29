"use client";

import { useState } from "react";
import { RefreshCw, Trash2 } from "lucide-react";
import { toast } from "sonner";

import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { objectStorageApi, type ObjectStorageKey } from "@/lib/api/object-storage";
import { errorMessage } from "@/lib/errors";
import { formatDateTime } from "@/lib/format-time";
import { confirmAction } from "@/providers/confirmation-provider";
import type { Site } from "@/types/api";
import { ObjectStorageStatus } from "./status-badge";

export function KeyTable({
  keys,
  sites,
  isLoading,
  canCreate,
  canRevoke,
  onRotate,
  onChanged,
}: {
  keys: ObjectStorageKey[];
  sites: Site[];
  isLoading: boolean;
  canCreate: boolean;
  canRevoke: boolean;
  onRotate: (key: ObjectStorageKey) => void;
  onChanged: () => void;
}) {
  const [busyId, setBusyId] = useState<string | null>(null);

  const revoke = async (key: ObjectStorageKey) => {
    const confirmed = await confirmAction({
      title: "Revoke access key",
      description: `Revoke ${key.name} (${key.accessKeyId})? Clients that use it lose access. This can't be undone.`,
      confirmLabel: "Revoke",
    });
    if (!confirmed) return;
    setBusyId(key.id);
    try {
      await objectStorageApi.revokeKey(key);
      toast.success(`Revoking ${key.name}`);
      onChanged();
    } catch (error) {
      toast.error(errorMessage(error, "Failed to revoke access key"));
    } finally {
      setBusyId(null);
    }
  };

  return (
    <ResourceTable
      columns={["Name", "Access Key ID", "Buckets", "Access", "Site", "Expires", "Status"]}
      isLoading={isLoading}
      isEmpty={keys.length === 0}
      emptyMessage="No access keys found. An S3 client needs one to use a bucket."
      hasActions={canCreate || canRevoke}
    >
      {keys.map((key) => {
        const deleting = key.status === "deleting";
        return (
          <TableRow key={key.id}>
            <TableCell className="font-medium">
              {key.name}
              {key.replacedById && <p className="text-xs text-muted-foreground">Replaced</p>}
            </TableCell>
            <TableCell className="font-mono text-foreground/80">{key.accessKeyId}</TableCell>
            <TableCell className="max-w-60 whitespace-normal text-foreground/80">
              {key.buckets.map(({ name }) => name).join(", ") || "None left"}
            </TableCell>
            <TableCell className="text-foreground/80">
              {key.access === "readWrite" ? "Read and write" : "Read"}
            </TableCell>
            <TableCell className="text-foreground/80">
              {sites.find((site) => site.id === key.siteId)?.name ?? "—"}
            </TableCell>
            <TableCell className="text-foreground/80">
              {key.expiresAt ? formatDateTime(key.expiresAt) : "Never"}
            </TableCell>
            <TableCell>
              <ObjectStorageStatus item={key} />
            </TableCell>
            {(canCreate || canRevoke) && (
              <TableCell className="text-right">
                {canCreate && (
                  <RowAction
                    icon={RefreshCw}
                    label={`Rotate ${key.name}`}
                    title={
                      deleting
                        ? "Being revoked"
                        : key.replacedById
                          ? "Already replaced"
                          : "Replace with a new key"
                    }
                    disabled={deleting || !!key.replacedById}
                    onClick={() => onRotate(key)}
                  />
                )}
                {canRevoke && (
                  <RowAction
                    icon={Trash2}
                    destructive
                    label={`Revoke ${key.name}`}
                    title={deleting ? "Being revoked" : "Revoke access key"}
                    disabled={deleting}
                    busy={busyId === key.id}
                    onClick={() => void revoke(key)}
                  />
                )}
              </TableCell>
            )}
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
