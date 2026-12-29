"use client";

import { formatDate, formatDateTime, formatTime } from "@/lib/format-time";

import { useState } from "react";
import {
  Cpu,
  Download,
  HardDrive,
  MemoryStick,
  Clock,
  FileType,
  Hash,
  Pencil,
  Plus,
  Settings,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { MetadataCard, metadataTargets } from "@/components/metadata";
import { PlaceAccess } from "@/components/policies";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import {
  DetailGrid,
  DetailPageHeader,
  DetailPageLoading,
  DetailPageMissing,
  DetailPageShell,
  StatCard,
} from "@/components/ui/detail-page-shell";
import { Badge } from "@/components/ui/badge";
import { DetailQueryError } from "@/components/ui/detail-query-error";
import { AddArtifactDialog } from "@/components/images/add-artifact-dialog";
import { EditImageDialog } from "@/components/images/edit-image-dialog";
import { ImageStatusBadge } from "@/components/images/image-status-badge";
import { useImage, useDeleteArtifact } from "@/lib/hooks/use-images";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { imagesApi } from "@/lib/api/images";
import { formatCapacity, formatMemory } from "@/lib/format-bytes";
import type { ArtifactKind } from "@/types/api";

// An image's boot defaults are optional. Missing *or* zero reads as unset — a
// zero-byte default would boot nothing, so it is an absent value spelled badly.
function formatDefault(bytes: number | undefined, format: (bytes: number) => string): string {
  return bytes ? format(bytes) : "Not set";
}

export function ImageDetailPage({
  imageId: id,
  projectId,
}: {
  imageId: string;
  projectId: string;
}) {
  const { data: image, isLoading, error, refetch } = useImage(projectId, id);
  const [editOpen, setEditOpen] = useState(false);
  const [addArtifactOpen, setAddArtifactOpen] = useState(false);
  const { permissions } = usePermissions([
    { key: "update", action: "image:update", node: { type: "image", id } },
  ]);
  const deleteArtifact = useDeleteArtifact(projectId);

  if (!id || !projectId) {
    return (
      <DetailPageMissing
        message={!id ? "No Image ID provided" : "No Project ID provided"}
        backHref="/images"
        backLabel="Back to Images"
      />
    );
  }

  if (isLoading) {
    return <DetailPageLoading />;
  }

  if (error || !image) {
    return (
      <DetailQueryError
        resourceName="Image"
        backHref="/images"
        backLabel="Back to Images"
        error={error}
        onRetry={() => void refetch()}
      />
    );
  }

  const diskArtifact = image.artifacts.find(
    (artifact) =>
      artifact.kind === "disk-image" && artifact.status === "ready"
  );

  return (
    <DetailPageShell>
      <DetailPageHeader
        backHref="/images"
        backLabel="Back to Images"
        title={image.name}
        badge={
          <ImageStatusBadge
              status={image.status}
              downloadProgress={image.downloadProgress}
          />
        }
        description={image.description}
        actions={
          <div className="flex items-center gap-2">
          <Button
            variant="outline"
            className="border-input"
            disabled={!diskArtifact}
            onClick={() =>
              diskArtifact &&
              window.open(
                imagesApi.getDownloadURL(projectId, id, diskArtifact.kind),
                "_blank"
              )
            }
          >
            <Download className="h-4 w-4" />
            Download
          </Button>
          <Button
            variant="outline"
            className="border-input"
            onClick={() => setEditOpen(true)}
          >
            <Pencil className="h-4 w-4" />
            Edit
          </Button>
          </div>
        }
      />

      {editOpen && (
        <EditImageDialog
          image={image}
          projectId={projectId}
          open={editOpen}
          onOpenChange={setEditOpen}
        />
      )}

      {addArtifactOpen && (
        <AddArtifactDialog
          image={image}
          projectId={projectId}
          open
          onOpenChange={setAddArtifactOpen}
        />
      )}

      {/* Overview */}
      <DetailGrid>
        <StatCard title="Size" icon={<HardDrive className="h-4 w-4" />}>
            <div className="text-xl font-bold text-foreground">
              {image.sizeFormatted || "—"}
            </div>
        </StatCard>
        <StatCard title="Format" icon={<FileType className="h-4 w-4" />}>
            <div className="text-xl font-bold text-foreground uppercase">
              {image.format || "—"}
            </div>
        </StatCard>
        <StatCard title="Created" icon={<Clock className="h-4 w-4" />}>
            <div className="text-sm font-medium text-foreground">
              {image.createdAt
                ? formatDate(image.createdAt)
                : "-"}
            </div>
            <p className="text-sm text-muted-foreground">
              {image.createdAt
                ? formatTime(image.createdAt)
                : ""}
            </p>
        </StatCard>
        <StatCard title="Checksum" icon={<Hash className="h-4 w-4" />}>
            <div className="text-xs font-mono text-foreground truncate">
              {image.checksum || "Not available"}
            </div>
        </StatCard>
      </DetailGrid>

      {/* Details */}
      <Card className="bg-card border-border">
        <CardHeader>
          <CardTitle className="text-lg font-semibold text-foreground">
            Details
          </CardTitle>
        </CardHeader>
        <CardContent className="space-y-4">
          <div className="grid grid-cols-2 gap-4 text-sm">
            <div>
              <p className="text-muted-foreground">ID</p>
              <p className="text-foreground font-mono">{image.id}</p>
            </div>
            <div>
              <p className="text-muted-foreground">Filename</p>
              <p className="text-foreground">{image.filename || "—"}</p>
            </div>
            {image.sourceURL && (
              <div className="col-span-2">
                <p className="text-muted-foreground">Source URL</p>
                <p className="text-foreground break-all">{image.sourceURL}</p>
              </div>
            )}
            <div>
              <p className="text-muted-foreground">Last Updated</p>
              <p className="text-foreground">
                {image.updatedAt
                  ? formatDateTime(image.updatedAt)
                  : "-"}
              </p>
            </div>
          </div>
        </CardContent>
      </Card>

      {/* Artifacts */}
      <Card className="bg-card border-border">
        <CardHeader>
          <CardTitle className="text-lg font-semibold text-foreground flex items-center justify-between">
            <span>Artifacts</span>
            <span className="flex items-center gap-3">
              {image.compatibleHypervisors &&
                image.compatibleHypervisors.length > 0 && (
                  <span className="flex items-center gap-1">
                    {image.compatibleHypervisors.map((h) => (
                      <Badge
                        key={h}
                        variant="outline"
                        className="border-input text-foreground/80 capitalize"
                      >
                        {h}
                      </Badge>
                    ))}
                  </span>
                )}
              {permissions.update && (
                <Button
                  variant="outline"
                  size="sm"
                  onClick={() => setAddArtifactOpen(true)}
                >
                  <Plus className="h-4 w-4" />
                  Add Artifact
                </Button>
              )}
            </span>
          </CardTitle>
        </CardHeader>
        <CardContent>
          {image.artifacts && image.artifacts.length > 0 ? (
            <div className="space-y-2">
              {image.artifacts.map((artifact) => (
                <div
                  key={artifact.kind}
                  className="flex items-center justify-between rounded-md bg-muted/50 px-3 py-2"
                >
                  <div className="flex items-center gap-3 min-w-0">
                    <Badge className="bg-muted text-foreground">
                      {artifact.kind}
                    </Badge>
                    <span className="text-sm text-foreground truncate">
                      {artifact.filename}
                    </span>
                    {artifact.status === "ready" ? (
                      <span className="text-xs text-muted-foreground">
                        {formatMemory(artifact.size)}
                        {artifact.format ? ` · ${artifact.format}` : ""}
                      </span>
                    ) : artifact.status === "error" ? (
                      <span className="text-xs text-destructive truncate">
                        {artifact.errorMessage || "Fetch failed"}
                      </span>
                    ) : (
                      <span className="text-xs text-info">
                        {artifact.status === "downloading"
                          ? `Downloading${
                              artifact.downloadProgress != null
                                ? ` ${artifact.downloadProgress}%`
                                : "..."
                            }`
                          : "Pending..."}
                      </span>
                    )}
                  </div>
                  <div className="flex items-center gap-1">
                    {artifact.status === "ready" && (
                      <Button
                        variant="ghost"
                        size="sm"
                        onClick={() =>
                          window.open(
                            imagesApi.getDownloadURL(
                              projectId,
                              id,
                              artifact.kind
                            ),
                            "_blank"
                          )
                        }
                      >
                        <Download className="h-4 w-4" />
                        Download
                      </Button>
                    )}
                    <Button
                      variant="ghost"
                      size="sm"
                      className="text-destructive hover:text-destructive hover:bg-accent"
                      disabled={deleteArtifact.isPending}
                      onClick={() =>
                        deleteArtifact.mutate({
                          imageId: id,
                          kind: artifact.kind as ArtifactKind,
                        })
                      }
                    >
                      Remove
                    </Button>
                  </div>
                </div>
              ))}
            </div>
          ) : (
            <p className="text-sm text-muted-foreground">
              No artifacts registered yet. Firecracker images need a kernel and
              a rootfs; QEMU images need a disk image.
            </p>
          )}
        </CardContent>
      </Card>

      {/* Default VM Settings */}
      {(image.defaultCpu || image.defaultMemory || image.defaultDisk) && (
        <Card className="bg-card border-border">
          <CardHeader>
            <CardTitle className="text-lg font-semibold text-foreground flex items-center gap-2">
              <Settings className="h-5 w-5" />
              Default VM Settings
            </CardTitle>
          </CardHeader>
          <CardContent>
            <div className="grid grid-cols-3 gap-4">
              <div className="flex items-center gap-2">
                <Cpu className="h-4 w-4 text-muted-foreground" />
                <div>
                  <p className="text-sm text-muted-foreground">CPU</p>
                  <p className="text-foreground">
                    {image.defaultCpu ? `${image.defaultCpu} cores` : "Not set"}
                  </p>
                </div>
              </div>
              <div className="flex items-center gap-2">
                <MemoryStick className="h-4 w-4 text-muted-foreground" />
                <div>
                  <p className="text-sm text-muted-foreground">Memory</p>
                  <p className="text-foreground">{formatDefault(image.defaultMemory, formatMemory)}</p>
                </div>
              </div>
              <div className="flex items-center gap-2">
                <HardDrive className="h-4 w-4 text-muted-foreground" />
                <div>
                  <p className="text-sm text-muted-foreground">Disk</p>
                  <p className="text-foreground">{formatDefault(image.defaultDisk, formatCapacity)}</p>
                </div>
              </div>
            </div>
          </CardContent>
        </Card>
      )}

      <MetadataCard target={metadataTargets.image(projectId)(image)} />
      <PlaceAccess type="image" id={id} />
    </DetailPageShell>
  );
}
