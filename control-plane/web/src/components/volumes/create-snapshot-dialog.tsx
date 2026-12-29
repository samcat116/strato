"use client";

import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";

import { useState } from "react";
import { MetadataFields, projectNode, useMetadataDraft } from "@/components/metadata";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { NativeSelect } from "@/components/ui/native-select";
import { DEFAULT_RETENTION, SnapshotRetentionField, retentionSeconds } from "@/components/ui/snapshot-retention-field";
import { volumesApi } from "@/lib/api/volumes";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { volumeCanBeCopied } from "@/lib/volume-guards";
import { toast } from "sonner";
import type { Volume } from "@/types/api";

interface CreateSnapshotDialogProps {
  /** Fixed target volume; when omitted, `volumes` is shown as a selector. */
  volume?: Volume;
  /** Candidate volumes for the selector variant (snapshots page). */
  volumes?: Volume[];
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onSuccess?: () => void;
}

export function CreateSnapshotDialog({
  volume,
  volumes,
  open,
  onOpenChange,
  onSuccess,
}: CreateSnapshotDialogProps) {
  const { isLoading, run } = useAcceptedMutation();
  const [volumeId, setVolumeId] = useState(volume?.id ?? "");
  const [name, setName] = useState("");
  const [description, setDescription] = useState("");
  const [keepFor, setKeepFor] = useState(DEFAULT_RETENTION);
  // A snapshot starts with its volume's labels and annotations.
  const metadata = useMetadataDraft(volume);

  const candidateVolumes = (volumes ?? []).filter(
    (v) => v.id && volumeCanBeCopied(v)
  );
  const target = volume ?? candidateVolumes.find((v) => v.id === volumeId);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    const targetId = volume?.id ?? volumeId;
    if (!targetId) {
      toast.error("Please select a volume");
      return;
    }

    const trimmedName = name.trim();
    if (!trimmedName) {
      toast.error("Please enter a snapshot name");
      return;
    }

    const changes = metadata.checkedChanges();
    if (!changes) return;

    const payload = {
      name: trimmedName,
      description: description.trim() || undefined,
      ttlSeconds: retentionSeconds(keepFor),
      ...changes,
    };
    await run({
      intentKey: JSON.stringify(["POST", `/api/volumes/${targetId}/snapshot`, payload]),
      request: (idempotencyKey) =>
        volumesApi.snapshot(targetId, payload, idempotencyKey),
      watch: {
        kind: "create",
        resourceKind: "volume_snapshot",
        resourceName: trimmedName,
      },
      errorMessage: "Failed to create snapshot",
      successMessage: `Snapshot "${trimmedName}" is being created`,
      onSuccess: () => {
        onOpenChange(false);
        onSuccess?.();
        setName("");
        setDescription("");
        setKeepFor(DEFAULT_RETENTION);
        metadata.reset(volume);
        if (!volume) setVolumeId("");
      },
    });
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="bg-card border-border text-foreground">
        <DialogHeader>
          <DialogTitle>
            {volume ? `Snapshot ${volume.name}` : "Create Snapshot"}
          </DialogTitle>
          <DialogDescription className="text-muted-foreground">
            Capture a point-in-time copy of the volume.
          </DialogDescription>
        </DialogHeader>
        <form onSubmit={handleSubmit}>
          <div className="space-y-4 py-4">
            {!volume && (
              <div className="space-y-2">
                <Label htmlFor="snapshotVolume" className="text-foreground">
                  Volume
                </Label>
                {candidateVolumes.length === 0 ? (
                  <div className="text-sm text-muted-foreground py-2">
                    No volumes can be snapshotted right now. A volume outside
                    a Ceph pool must be detached from its VM first.
                  </div>
                ) : (
                  <NativeSelect
                    id="snapshotVolume"
                    value={volumeId}
                    onChange={(e) => {
                      setVolumeId(e.target.value);
                      metadata.reset(candidateVolumes.find((v) => v.id === e.target.value));
                    }}
                    disabled={isLoading}
                  >
                    <option value="" disabled>
                      Select a volume
                    </option>
                    {candidateVolumes.map((v) => (
                      <option key={v.id} value={v.id!}>
                        {v.name} ({v.sizeFormatted})
                      </option>
                    ))}
                  </NativeSelect>
                )}
              </div>
            )}
            {target?.vmId && (
              <p className="text-sm text-muted-foreground">
                A VM is using this volume. As after a power loss, the snapshot
                won&apos;t have writes that the VM hasn&apos;t flushed to disk
                yet.
              </p>
            )}
            <div className="space-y-2">
              <Label htmlFor="snapshotName" className="text-foreground">
                Name
              </Label>
              <Input
                id="snapshotName"
                placeholder="before-upgrade"
                value={name}
                onChange={(e) => setName(e.target.value)}
                className="bg-background border-border text-foreground"
                disabled={isLoading}
                autoFocus
              />
            </div>
            <div className="space-y-2">
              <Label htmlFor="snapshotDescription" className="text-foreground">
                Description
              </Label>
              <Input
                id="snapshotDescription"
                placeholder="Snapshot before OS upgrade"
                value={description}
                onChange={(e) => setDescription(e.target.value)}
                className="bg-background border-border text-foreground"
                disabled={isLoading}
              />
            </div>
            <SnapshotRetentionField
              id="snapshotKeepFor"
              value={keepFor}
              onChange={setKeepFor}
              disabled={isLoading}
            />
            {target && (
              <MetadataFields
                draft={metadata}
                node={projectNode(target.projectId)}
                labels={target.labels}
              />
            )}
          </div>
          <DialogSubmitFooter
            submitLabel="Create Snapshot"
            pendingLabel="Creating..."
            isPending={isLoading}
            disabled={(!volume && candidateVolumes.length === 0)}
            onCancel={() => onOpenChange(false)}
          />
        </form>
      </DialogContent>
    </Dialog>
  );
}
