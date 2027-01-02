"use client";

import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";

import { useState } from "react";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { volumesApi } from "@/lib/api/volumes";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { toast } from "sonner";

import type { Volume } from "@/types/api";

interface ResizeVolumeDialogProps {
  volume: Volume;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onSuccess?: () => void;
}

// The API request field is spelled `sizeGB`, but the unit has always been
// binary — one of these is a gibibyte.
const GB = 1024 * 1024 * 1024;

export function ResizeVolumeDialog({
  volume,
  open,
  onOpenChange,
  onSuccess,
}: ResizeVolumeDialogProps) {
  // The floor is the size already *requested*, because that is what the
  // endpoint compares against — a grow to less than an outstanding one is
  // refused with a 400 even when the image on disk is smaller still.
  const currentSizeGB = Math.ceil(volume.size / GB);
  // What is actually on disk, when the owning agent has reported it. A grow the
  // agent has refused leaves the two apart for as long as the refusal holds
  // (backend STR-199), and telling the operator the requested number is
  // "current" is the conflation that made a refused grow look applied.
  const growOutstanding =
    volume.observedSize != null && volume.observedSize < volume.size;
  const sizeSummary =
    volume.observedSize == null || volume.observedSizeFormatted == null
      ? `Requested size: ${volume.sizeFormatted}. Waiting for a disk size report.`
      : growOutstanding
        ? `On disk: ${volume.observedSizeFormatted} (${volume.sizeFormatted} requested, not applied yet).`
        : `Current size: ${volume.observedSizeFormatted}.`;
  const { isLoading, run } = useAcceptedMutation();
  const [sizeGB, setSizeGB] = useState(String(currentSizeGB));

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    const newSize = parseInt(sizeGB);
    if (!newSize || newSize <= currentSizeGB) {
      toast.error(
        `New size must be larger than the size already requested (${volume.sizeFormatted})`
      );
      return;
    }

    const payload = { sizeGB: newSize };
    await run({
      intentKey: JSON.stringify(["POST", `/api/volumes/${volume.id}/resize`, payload]),
      request: (idempotencyKey) =>
        volumesApi.resize(volume.id!, payload, idempotencyKey),
      watch: {
        kind: "resize",
        resourceKind: "volume",
        resourceId: volume.id!,
        resourceName: volume.name,
      },
      errorMessage: "Failed to resize volume",
      onSuccess: () => {
        onOpenChange(false);
        onSuccess?.();
      },
    });
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="bg-card border-border text-foreground">
        <DialogHeader>
          <DialogTitle>Resize {volume.name}</DialogTitle>
          <DialogDescription className="text-muted-foreground">
            {sizeSummary} Volumes can only grow.
            {volume.vmId &&
              " Online growth requires a supported QEMU disk and libvirt 12.3 or later. Other setups may need the VM to stop."}
            {" "}After the disk grows, expand the partition if needed and grow
            the filesystem inside the VM.
          </DialogDescription>
        </DialogHeader>
        <form onSubmit={handleSubmit}>
          <div className="space-y-4 py-4">
            <div className="space-y-2">
              <Label htmlFor="resizeSize" className="text-foreground">
                New Size (GiB)
              </Label>
              <Input
                id="resizeSize"
                type="number"
                min={currentSizeGB + 1}
                value={sizeGB}
                onChange={(e) => setSizeGB(e.target.value)}
                className="bg-background border-border text-foreground"
                disabled={isLoading}
                autoFocus
              />
            </div>
          </div>
          <DialogSubmitFooter
            submitLabel="Resize"
            pendingLabel="Resizing..."
            isPending={isLoading}
            onCancel={() => onOpenChange(false)}
          />
        </form>
      </DialogContent>
    </Dialog>
  );
}
