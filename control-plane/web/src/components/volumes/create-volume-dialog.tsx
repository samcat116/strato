"use client";

import { useMemo, useState } from "react";
import { MetadataFields, projectNode, useMetadataDraft } from "@/components/metadata";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { DialogForm } from "@/components/ui/dialog-form";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import {
  EnvironmentField,
  selectedEnvironment,
  type EnvironmentChoice,
} from "@/components/projects/environment-field";
import { volumesApi } from "@/lib/api/volumes";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { useImages } from "@/lib/hooks/use-images";
import { useProjectStoragePools } from "@/lib/hooks";
import { useProjectVolumeSnapshots } from "@/lib/hooks/use-volumes";
import { useProjectContext, NO_PROJECT_DESCRIPTION } from "@/providers";
import { toast } from "sonner";

import type { VolumeBlockMode, VolumeFormat, VolumeType } from "@/types/api";
import {
  NO_IO_LIMITS,
  VolumeIOLimitFields,
  ioLimitsFromDraft,
} from "./volume-io-limit-fields";

interface CreateVolumeDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onCreated?: () => void;
}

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
    sourceSnapshotId: "",
    poolId: "",
    poolProjectId: "",
    environment: null as EnvironmentChoice | null,
  });
  const [ioLimits, setIOLimits] = useState(NO_IO_LIMITS);
  const metadata = useMetadataDraft();

  // The volume is created in the project selected in the header switcher.
  const { currentProject } = useProjectContext();
  const projectId = currentProject?.id;
  const { data: images, isLoading: imagesLoading } = useImages(projectId);
  const { data: snapshots } = useProjectVolumeSnapshots(open ? projectId : undefined);
  const exportedSnapshots = useMemo(
    () =>
      (snapshots ?? []).filter(
        (snapshot) => snapshot.id && snapshot.exportedAt && snapshot.status === "available"
      ),
    [snapshots]
  );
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

  const handleSourceChange = (value: string) => {
    const [kind, id = ""] = value.split(":");
    const snapshot =
      kind === "snapshot" ? exportedSnapshots.find((item) => item.id === id) : undefined;
    // A volume made from a snapshot starts with the snapshot's labels.
    if (snapshot || formData.sourceSnapshotId) metadata.reset(snapshot);
    setFormData((current) => ({
      ...current,
      sourceImageId: kind === "image" ? id : "",
      sourceSnapshotId: snapshot?.id ?? "",
      // The volume can't be smaller than what goes into it.
      sizeGB: snapshot
        ? String(Math.max(parseInt(current.sizeGB) || 0, Math.ceil(snapshot.size / 1024 ** 3)))
        : current.sizeGB,
    }));
  };

  const resetForm = () => {
    setFormData({
      name: "",
      description: "",
      sizeGB: "10",
      format: "qcow2",
      volumeType: "data",
      blockMode: "conservative",
      sourceImageId: "",
      sourceSnapshotId: "",
      poolId: "",
      poolProjectId: "",
      environment: null,
    });
    setIOLimits(NO_IO_LIMITS);
    metadata.reset();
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

    const changes = metadata.checkedChanges();
    if (!changes) return;

    // Accepted, not created: the agent still has to place and materialize
    // it, and MutationWatcher toasts the outcome (backend STR-148).
    const payload = {
      name,
      description: formData.description.trim() || undefined,
      projectId,
      environment: selectedEnvironment(currentProject, formData.environment),
      sizeGB,
      format: formData.format,
      volumeType: formData.volumeType,
      blockMode: formData.blockMode,
      sourceImageId: formData.sourceImageId || undefined,
      sourceSnapshotId: formData.sourceSnapshotId || undefined,
      poolId: selectedPoolId || undefined,
      ...ioLimitsFromDraft(ioLimits),
      ...changes,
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
      <DialogContent size="lg">
        <DialogHeader>
          <DialogTitle>Create Volume</DialogTitle>
          <DialogDescription>
            {currentProject
              ? `Create a new volume in ${currentProject.name}`
              : NO_PROJECT_DESCRIPTION}
          </DialogDescription>
        </DialogHeader>
        <DialogForm
          onSubmit={handleSubmit}
          disabled={isLoading}
          footer={
            <DialogSubmitFooter
              submitLabel="Create Volume"
              pendingLabel="Creating..."
              isPending={isLoading}
              disabled={!projectId || poolsQuery.isLoading || !!poolsQuery.error}
              onCancel={() => onOpenChange(false)}
            />
          }
        >
          <div className="grid gap-4 sm:grid-cols-2">
            <Field id="volumeName" label="Name">
              <Input
                id="volumeName"
                placeholder="my-volume"
                value={formData.name}
                onChange={(e) =>
                  setFormData({ ...formData, name: e.target.value })
                }
                autoFocus
              />
            </Field>
            <Field id="volumeDescription" label="Description (optional)">
              <Input
                id="volumeDescription"
                placeholder="Data disk for my-vm"
                value={formData.description}
                onChange={(e) =>
                  setFormData({ ...formData, description: e.target.value })
                }
              />
            </Field>
          </div>
          <div className="grid grid-cols-2 gap-4 sm:grid-cols-3">
            <Field id="volumeSize" label="Size (GiB)">
              <Input
                id="volumeSize"
                type="number"
                min="1"
                value={formData.sizeGB}
                onChange={(e) =>
                  setFormData({ ...formData, sizeGB: e.target.value })
                }
              />
            </Field>
            <Field id="volumeFormat" label="Format">
              <NativeSelect
                id="volumeFormat"
                value={formData.format}
                onChange={(e) =>
                  setFormData({
                    ...formData,
                    format: e.target.value as VolumeFormat,
                  })
                }
                disabled={selectedPool?.mode === "ceph"}
              >
                <option value="qcow2">qcow2</option>
                <option value="raw">raw</option>
              </NativeSelect>
            </Field>
            <Field id="volumeType" label="Type">
              <NativeSelect
                id="volumeType"
                value={formData.volumeType}
                onChange={(e) =>
                  setFormData({
                    ...formData,
                    volumeType: e.target.value as VolumeType,
                  })
                }
              >
                <option value="data">Data</option>
                <option value="boot">Boot</option>
              </NativeSelect>
            </Field>
          </div>
          <div className="grid gap-4 sm:grid-cols-2">
            <Field
              id="volumeSource"
              label="Source (optional)"
              info="A disk image, or a snapshot that was copied to object storage."
            >
              <NativeSelect
                id="volumeSource"
                value={
                  formData.sourceSnapshotId
                    ? `snapshot:${formData.sourceSnapshotId}`
                    : formData.sourceImageId && `image:${formData.sourceImageId}`
                }
                onChange={(e) => handleSourceChange(e.target.value)}
                disabled={imagesLoading}
              >
                <option value="">
                  {imagesLoading ? "Loading images..." : "None (empty volume)"}
                </option>
                {readyImages.length > 0 && (
                  <optgroup label="Images">
                    {readyImages.map((image) => (
                      <option key={image.id} value={`image:${image.id}`}>
                        {image.name}
                        {image.sizeFormatted ? ` (${image.sizeFormatted})` : ""}
                      </option>
                    ))}
                  </optgroup>
                )}
                {exportedSnapshots.length > 0 && (
                  <optgroup label="Snapshots in object storage">
                    {exportedSnapshots.map((snapshot) => (
                      <option key={snapshot.id} value={`snapshot:${snapshot.id}`}>
                        {snapshot.name} ({snapshot.sizeFormatted})
                      </option>
                    ))}
                  </optgroup>
                )}
              </NativeSelect>
            </Field>
            <EnvironmentField
              id="volumeEnvironment"
              project={currentProject}
              value={formData.environment}
              onChange={(environment) =>
                setFormData({ ...formData, environment })
              }
              info="Attaches only to VMs in this environment, and counts toward its quota."
            />
          </div>
          <div className="grid gap-4 sm:grid-cols-2">
            <Field
              id="volumeStoragePool"
              label="Storage pool"
              hint={
                poolsQuery.error
                  ? "Storage pools could not be loaded; volume creation is disabled."
                  : selectedPool?.mode === "ceph"
                    ? undefined
                    : "Local volumes stay on the agent that creates them."
              }
              info={
                selectedPool?.mode === "ceph"
                  ? "Raw format. Any host at this site that uses the Ceph cluster can attach it."
                  : undefined
              }
            >
              <NativeSelect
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
                disabled={poolsQuery.isLoading || !!poolsQuery.error}
              >
                <option value="">
                  {poolsQuery.isLoading
                    ? "Loading storage pools..."
                    : "Default local pool"}
                </option>
                {selectablePools.map((pool) => (
                  <option key={pool.id} value={pool.id}>
                    {pool.name}
                    {pool.mode === "ceph"
                      ? ` · Ceph ${pool.cephPoolName}/${pool.cephNamespace}`
                      : ""}
                  </option>
                ))}
              </NativeSelect>
            </Field>
            <Field
              id="volumeBlockMode"
              label="QEMU block I/O mode"
              info="Direct I/O is used only if the agent finds that the volume supports it. If not, the volume shows why."
            >
              <NativeSelect
                id="volumeBlockMode"
                value={formData.blockMode}
                onChange={(event) =>
                  setFormData({
                    ...formData,
                    blockMode: event.target.value as VolumeBlockMode,
                  })
                }
              >
                <option value="conservative">Conservative (default)</option>
                <option value="direct">Direct I/O when supported</option>
                <option value="cachedShared">Cached shared base</option>
              </NativeSelect>
            </Field>
          </div>
          <div className="grid grid-cols-2 gap-4">
            <VolumeIOLimitFields value={ioLimits} onChange={setIOLimits} />
          </div>
          <MetadataFields
            columns
            draft={metadata}
            node={projectNode(projectId)}
            labels={
              exportedSnapshots.find((item) => item.id === formData.sourceSnapshotId)?.labels
            }
          />
          {selectedPool?.clusterCapacity?.acceptsNewStorage === false && (
            <p role="alert" className="text-xs text-destructive">
              {selectedPool.clusterCapacity.state === "preparing"
                ? "This pool's Ceph cluster is still being told about the project. Try again in a minute."
                : "This pool's Ceph cluster is nearly full and takes no new volumes, whatever your quota allows. Ask an operator to add capacity."}
            </p>
          )}
        </DialogForm>
      </DialogContent>
    </Dialog>
  );
}
