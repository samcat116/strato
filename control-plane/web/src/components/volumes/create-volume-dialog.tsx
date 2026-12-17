"use client";

import { useMemo, useState } from "react";
import { Loader2 } from "lucide-react";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { volumesApi } from "@/lib/api/volumes";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { useImages } from "@/lib/hooks/use-images";
import { useProjectStoragePools } from "@/lib/hooks";
import { useProjectContext, NO_PROJECT_DESCRIPTION } from "@/providers";
import { toast } from "sonner";

import type { VolumeBlockMode, VolumeFormat, VolumeType } from "@/types/api";

interface CreateVolumeDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onCreated?: () => void;
}

const selectClassName =
  "w-full h-9 px-3 py-2 bg-background border border-border text-foreground rounded-md text-sm focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-transparent disabled:opacity-50 disabled:cursor-not-allowed";

export function CreateVolumeDialog({
  open,
  onOpenChange,
  onCreated,
}: CreateVolumeDialogProps) {
  const { isLoading, run } = useAcceptedMutation();
  const [formData, setFormData] = useState({
    name: "",
    description: "",
    sizeGB: "10",
    format: "qcow2" as VolumeFormat,
    volumeType: "data" as VolumeType,
    blockMode: "conservative" as VolumeBlockMode,
    sourceImageId: "",
    poolId: "",
    poolProjectId: "",
  });

  // The volume is created in the project selected in the header switcher.
  const { currentProject } = useProjectContext();
  const projectId = currentProject?.id;
  const { data: images, isLoading: imagesLoading } = useImages(projectId);
  const poolsQuery = useProjectStoragePools(projectId);
  const selectablePools = useMemo(
    () =>
      (poolsQuery.data ?? []).filter(
        (pool) =>
          pool.id &&
          !(pool.mode === "local" && pool.name === "default")
      ),
    [poolsQuery.data]
  );
  const selectedPoolId =
    formData.poolProjectId === projectId ? formData.poolId : "";
  const selectedPool = selectablePools.find(
    (pool) => pool.id === selectedPoolId
  );

  const readyImages = useMemo(
    () =>
      images?.filter(
        (img) =>
          img.status === "ready" &&
          img.id &&
          img.artifacts.some(
            (artifact) =>
              artifact.kind === "disk-image" && artifact.status === "ready"
          )
      ) || [],
    [images]
  );

  const resetForm = () => {
    setFormData({
      name: "",
      description: "",
      sizeGB: "10",
      format: "qcow2",
      volumeType: "data",
      blockMode: "conservative",
      sourceImageId: "",
      poolId: "",
      poolProjectId: "",
    });
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    if (poolsQuery.isLoading) {
      toast.error("Wait for storage pools to finish loading");
      return;
    }
    if (poolsQuery.error) {
      toast.error("Storage pools could not be loaded");
      return;
    }

    // Required: there is no default project to fall back to (issue #1059).
    // Without this the body would go out with the key dropped by
    // JSON.stringify and come back a 400 the user cannot act on.
    if (!projectId) {
      toast.error("Select a project first");
      return;
    }

    const name = formData.name.trim();
    if (!name) {
      toast.error("Please enter a volume name");
      return;
    }

    const sizeGB = parseInt(formData.sizeGB);
    if (!sizeGB || sizeGB < 1) {
      toast.error("Size must be at least 1 GiB");
      return;
    }

    // Accepted, not created: the agent still has to place and materialize
    // it, and MutationWatcher toasts the outcome (backend STR-148).
    const payload = {
      name,
      description: formData.description.trim() || undefined,
      projectId,
      sizeGB,
      format: formData.format,
      volumeType: formData.volumeType,
      blockMode: formData.blockMode,
      sourceImageId: formData.sourceImageId || undefined,
      poolId: selectedPoolId || undefined,
    };
    await run({
      intentKey: JSON.stringify(["POST", "/api/volumes", payload]),
      request: (idempotencyKey) => volumesApi.create(payload, idempotencyKey),
      watch: { kind: "create", resourceKind: "volume", resourceName: name },
      errorMessage: "Failed to create volume",
      onSuccess: () => {
        onOpenChange(false);
        onCreated?.();
        resetForm();
      },
    });
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="bg-card border-border text-foreground">
        <DialogHeader>
          <DialogTitle>Create Volume</DialogTitle>
          <DialogDescription className="text-muted-foreground">
            {currentProject
              ? `Create a new volume in ${currentProject.name}`
              : NO_PROJECT_DESCRIPTION}
          </DialogDescription>
        </DialogHeader>
        <form onSubmit={handleSubmit}>
          <div className="space-y-4 py-4">
            <div className="space-y-2">
              <Label htmlFor="volumeName" className="text-foreground">
                Name
              </Label>
              <Input
                id="volumeName"
                placeholder="my-volume"
                value={formData.name}
                onChange={(e) =>
                  setFormData({ ...formData, name: e.target.value })
                }
                className="bg-background border-border text-foreground"
                disabled={isLoading}
                autoFocus
              />
            </div>
            <div className="space-y-2">
              <Label htmlFor="volumeDescription" className="text-foreground">
                Description
              </Label>
              <Input
                id="volumeDescription"
                placeholder="Data disk for my-vm"
                value={formData.description}
                onChange={(e) =>
                  setFormData({ ...formData, description: e.target.value })
                }
                className="bg-background border-border text-foreground"
                disabled={isLoading}
              />
            </div>
            <div className="grid grid-cols-3 gap-4">
              <div className="space-y-2">
                <Label htmlFor="volumeSize" className="text-foreground">
                  Size (GiB)
                </Label>
                <Input
                  id="volumeSize"
                  type="number"
                  min="1"
                  value={formData.sizeGB}
                  onChange={(e) =>
                    setFormData({ ...formData, sizeGB: e.target.value })
                  }
                  className="bg-background border-border text-foreground"
                  disabled={isLoading}
                />
              </div>
              <div className="space-y-2">
                <Label htmlFor="volumeFormat" className="text-foreground">
                  Format
                </Label>
                <select
                  id="volumeFormat"
                  value={formData.format}
                  onChange={(e) =>
                    setFormData({
                      ...formData,
                      format: e.target.value as VolumeFormat,
                    })
                  }
                  disabled={isLoading || selectedPool?.mode === "ceph"}
                  className={selectClassName}
                >
                  <option value="qcow2">qcow2</option>
                  <option value="raw">raw</option>
                </select>
              </div>
              <div className="space-y-2">
                <Label htmlFor="volumeType" className="text-foreground">
                  Type
                </Label>
                <select
                  id="volumeType"
                  value={formData.volumeType}
                  onChange={(e) =>
                    setFormData({
                      ...formData,
                      volumeType: e.target.value as VolumeType,
                    })
                  }
                  disabled={isLoading}
                  className={selectClassName}
                >
                  <option value="data">Data</option>
                  <option value="boot">Boot</option>
                </select>
              </div>
            </div>
            <div className="space-y-2">
              <Label htmlFor="volumeStoragePool" className="text-foreground">
                Storage pool
              </Label>
              {poolsQuery.isLoading ? (
                <div className="flex items-center gap-2 text-sm text-muted-foreground">
                  <Loader2 className="h-4 w-4 animate-spin" />
                  Loading storage pools...
                </div>
              ) : (
                <select
                  id="volumeStoragePool"
                  value={selectedPoolId}
                  onChange={(event) => {
                    const pool = selectablePools.find(
                      (item) => item.id === event.target.value
                    );
                    setFormData((current) => ({
                      ...current,
                      poolId: event.target.value,
                      poolProjectId: projectId ?? "",
                      format: pool?.mode === "ceph" ? "raw" : current.format,
                    }));
                  }}
                  disabled={isLoading || !!poolsQuery.error}
                  className={selectClassName}
                >
                  <option value="">Default local pool</option>
                  {selectablePools.map((pool) => (
                    <option key={pool.id} value={pool.id}>
                      {pool.name}
                      {pool.mode === "ceph"
                        ? ` · Ceph ${pool.cephPoolName}/${pool.cephNamespace}`
                        : ""}
                    </option>
                  ))}
                </select>
              )}
              <p className="text-xs text-muted-foreground">
                {poolsQuery.error
                  ? "Storage pools could not be loaded; volume creation is disabled."
                  : selectedPool?.mode === "ceph"
                    ? "RBD volumes use raw format and can attach from any configured agent in the site."
                    : "Local volumes remain pinned to the agent that creates them."}
              </p>
              {selectedPool?.clusterCapacity?.acceptsNewStorage === false && (
                <p role="alert" className="text-xs text-destructive">
                  This pool&apos;s Ceph cluster is nearly full and is not
                  accepting new volumes, whatever your quota allows. Ask an
                  operator to add capacity.
                </p>
              )}
            </div>
            <div className="space-y-2">
              <Label htmlFor="volumeBlockMode" className="text-foreground">
                QEMU block I/O mode
              </Label>
              <select
                id="volumeBlockMode"
                value={formData.blockMode}
                onChange={(event) =>
                  setFormData({
                    ...formData,
                    blockMode: event.target.value as VolumeBlockMode,
                  })
                }
                disabled={isLoading}
                className={selectClassName}
              >
                <option value="conservative">Conservative (default)</option>
                <option value="direct">Direct I/O when supported</option>
                <option value="cachedShared">Cached shared base</option>
              </select>
              <p className="text-xs text-muted-foreground">
                Direct I/O is enabled only after the agent probes the actual
                QEMU, kernel, filesystem, and volume. Unsupported combinations
                stay conservative and report why.
              </p>
            </div>
            <div className="space-y-2">
              <Label htmlFor="volumeSourceImage" className="text-foreground">
                Source Image (optional)
              </Label>
              {imagesLoading ? (
                <div className="flex items-center gap-2 text-muted-foreground text-sm">
                  <Loader2 className="h-4 w-4 animate-spin" />
                  Loading images...
                </div>
              ) : (
                <select
                  id="volumeSourceImage"
                  value={formData.sourceImageId}
                  onChange={(e) =>
                    setFormData({ ...formData, sourceImageId: e.target.value })
                  }
                  disabled={isLoading}
                  className={selectClassName}
                >
                  <option value="">None (empty volume)</option>
                  {readyImages.map((image) => (
                    <option key={image.id} value={image.id!}>
                      {image.name}
                      {image.sizeFormatted ? ` (${image.sizeFormatted})` : ""}
                    </option>
                  ))}
                </select>
              )}
              <p className="text-xs text-muted-foreground">
                Populate the volume from a disk image instead of starting
                empty.
              </p>
            </div>
          </div>
          <DialogSubmitFooter
            submitLabel="Create Volume"
            pendingLabel="Creating..."
            isPending={isLoading}
            disabled={!projectId || poolsQuery.isLoading || !!poolsQuery.error}
            onCancel={() => onOpenChange(false)}
          />
        </form>
      </DialogContent>
    </Dialog>
  );
}
