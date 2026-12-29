"use client";

import { useState } from "react";
import { Pencil, Trash2 } from "lucide-react";
import { toast } from "sonner";

import { CopyButton } from "@/components/ui/copy-button";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { objectStorageApi, type Bucket, type ObjectStorageSpace } from "@/lib/api/object-storage";
import { errorMessage } from "@/lib/errors";
import { confirmAction } from "@/providers/confirmation-provider";
import type { Site } from "@/types/api";
import { SpaceUsage } from "./space-usage";
import { ObjectStorageStatus } from "./status-badge";

/** The space a project has reserved, one row for each site. */
export function SpaceTable({
  spaces,
  buckets,
  sites,
  isLoading,
  canReserve,
  onEdit,
  onChanged,
}: {
  spaces: ObjectStorageSpace[];
  buckets: Bucket[];
  sites: Site[];
  isLoading: boolean;
  canReserve: boolean;
  onEdit: (space: ObjectStorageSpace) => void;
  onChanged: () => void;
}) {
  const [busySite, setBusySite] = useState<string | null>(null);

  const release = async (space: ObjectStorageSpace, site: string) => {
    const confirmed = await confirmAction({
      title: "Release space",
      description: `Give up ${space.reservedGB} GiB at ${site}? The access keys for it stop working.`,
      confirmLabel: "Release",
    });
    if (!confirmed) return;
    setBusySite(space.siteId);
    try {
      await objectStorageApi.release(space.projectId, space.siteId);
      toast.success(`Releasing space at ${site}`);
      onChanged();
    } catch (error) {
      toast.error(errorMessage(error, "Failed to release space"));
    } finally {
      setBusySite(null);
    }
  };

  return (
    <ResourceTable
      columns={["Site", "Endpoint", "In Use", "Status"]}
      isLoading={isLoading}
      isEmpty={spaces.length === 0}
      emptyMessage={
        canReserve
          ? "Reserve space at a site first. Then you can create buckets there."
          : "This project has no space for buckets. Ask somebody who can edit the project to reserve some."
      }
      hasActions={canReserve}
    >
      {spaces.map((space) => {
        const site = sites.find(({ id }) => id === space.siteId)?.name ?? space.siteId;
        const deleting = space.status === "deleting";
        const hasBuckets = buckets.some(({ siteId }) => siteId === space.siteId);
        return (
          <TableRow key={space.siteId}>
            <TableCell className="font-medium">{site}</TableCell>
            <TableCell className="font-mono text-foreground/80">
              {space.endpoint}
              <CopyButton
                value={space.endpoint}
                label={`Copy endpoint of ${site}`}
                toastMessage="Endpoint copied to clipboard"
                variant="ghost"
                size="sm"
              />
            </TableCell>
            <TableCell>
              <SpaceUsage space={space} label={site} />
            </TableCell>
            <TableCell>
              <ObjectStorageStatus item={space} />
            </TableCell>
            {canReserve && (
              <TableCell className="text-right">
                <RowAction
                  icon={Pencil}
                  label={`Change space at ${site}`}
                  title={deleting ? "Being released" : "Change how much is reserved"}
                  disabled={deleting}
                  onClick={() => onEdit(space)}
                />
                <RowAction
                  icon={Trash2}
                  destructive
                  label={`Release space at ${site}`}
                  title={
                    deleting ? "Being released" : hasBuckets ? "Delete its buckets first" : "Release space"
                  }
                  disabled={deleting || hasBuckets}
                  busy={busySite === space.siteId}
                  onClick={() => void release(space, site)}
                />
              </TableCell>
            )}
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
