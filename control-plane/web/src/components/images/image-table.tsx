"use client";

import { LabelBadges, metadataTargets, useLabelSelection } from "@/components/metadata";
import { ResourceTable } from "@/components/ui/resource-table";
import { formatDate } from "@/lib/format-time";

import Link from "next/link";

import { TableCell, TableRow } from "@/components/ui/table";
import { ImageStatusBadge } from "./image-status-badge";
import { ImageActions } from "./image-actions";
import { usePermissions } from "@/lib/hooks/use-permissions";
import type { ActionCheckItem, Image } from "@/types/api";

interface ImageTableProps {
  images: Image[];
  /** The whole filtered list, when `images` is one page of it. */
  allItems?: Image[];
  projectId: string;
  isLoading?: boolean;
  onRefresh?: () => void;
}

export function ImageTable({
  images,
  allItems,
  projectId,
  isLoading,
  onRefresh,
}: ImageTableProps) {
  const { permissions } = usePermissions(images.flatMap((image): ActionCheckItem[] => image.id ? [
    { key: `${image.id}:update`, action: "image:update", node: { type: "image", id: image.id } },
    { key: `${image.id}:delete`, action: "image:delete", node: { type: "image", id: image.id } },
  ] : []));

  const selection = useLabelSelection(images, metadataTargets.image(projectId), allItems);

  return (
    <ResourceTable
      selection={selection.table}
      columns={[
        "Name",
        "Status",
        "Format",
        "Arch",
        "Compatible",
        "Size",
        "Created",
      ]}
      isLoading={isLoading}
      isEmpty={images.length === 0}
      emptyMessage="No images found. Upload an image or fetch from URL to get started."
    >
      {images.map((image) => (
        <TableRow key={image.id}>
          {selection.cell(image)}
          <TableCell>
            <Link href={`/images/${projectId}/${image.id}`} className="font-medium text-foreground hover:text-info">{image.name}</Link>
            {image.description && (
              <p className="text-sm text-muted-foreground truncate max-w-xs">
                {image.description}
              </p>
            )}
            {image.filename && (
              <p className="text-xs text-muted-foreground truncate max-w-xs">
                {image.filename}
              </p>
            )}
            <LabelBadges labels={image.labels} />
          </TableCell>
          <TableCell>
            <ImageStatusBadge
              status={image.status}
              downloadProgress={image.downloadProgress}
            />
            {image.errorMessage && (
              <p className="text-xs text-destructive mt-1 truncate max-w-xs">
                {image.errorMessage}
              </p>
            )}
          </TableCell>
          <TableCell className="text-foreground/80 uppercase">
            {image.format || "—"}
          </TableCell>
          <TableCell className="text-foreground/80">
            {image.architecture}
          </TableCell>
          <TableCell className="text-foreground/80">
            {image.compatibleHypervisors &&
            image.compatibleHypervisors.length > 0 ? (
              <div className="flex flex-wrap gap-1">
                {image.compatibleHypervisors.map((h) => (
                  <span
                    key={h}
                    className="rounded bg-muted px-1.5 py-0.5 text-xs text-foreground"
                  >
                    {h}
                  </span>
                ))}
              </div>
            ) : (
              <span className="text-muted-foreground">—</span>
            )}
          </TableCell>
          <TableCell className="text-foreground/80">
            {image.sizeFormatted || "—"}
          </TableCell>
          <TableCell className="text-foreground/80">
            {image.createdAt
              ? formatDate(image.createdAt)
              : "—"}
          </TableCell>
          <TableCell className="text-right">
            <ImageActions
              image={image}
              projectId={projectId}
              onActionComplete={onRefresh}
              allowedActions={{ update: permissions[`${image.id}:update`], delete: permissions[`${image.id}:delete`] }}
            />
          </TableCell>
        </TableRow>
      ))}
    </ResourceTable>
  );
}
