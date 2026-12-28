"use client";

import { useState } from "react";

import { FormDialogFrame } from "@/components/ui/form-dialog";
import { volumesApi } from "@/lib/api/volumes";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import type { Volume } from "@/types/api";
import {
  VolumeIOLimitFields,
  ioLimitsDraft,
  ioLimitsFromDraft,
} from "./volume-io-limit-fields";

/** Caps a volume's I/O. */
export function VolumeIOLimitsDialog({
  volume,
  onClose,
  onSaved,
}: {
  volume: Volume;
  onClose: () => void;
  onSaved: () => void;
}) {
  const [draft, setDraft] = useState(() => ioLimitsDraft(volume.ioLimits));
  const { isLoading, run } = useAcceptedMutation();

  const save = () => {
    const limits = ioLimitsFromDraft(draft);
    void run({
      intentKey: JSON.stringify([
        "POST",
        `/api/volumes/${volume.id}/io-limits`,
        limits,
      ]),
      request: (idempotencyKey) =>
        volumesApi.setIOLimits(volume.id!, limits, idempotencyKey),
      watch: {
        kind: "throttle",
        resourceKind: "volume",
        resourceId: volume.id!,
        resourceName: volume.name,
      },
      errorMessage: "Failed to set I/O limits",
      onSuccess: () => {
        onSaved();
        onClose();
      },
    });
  };

  return (
    <FormDialogFrame
      open
      onOpenChange={(open) => !open && onClose()}
      title="I/O Limits"
      description="Leave a field empty for no limit."
      info={`Caps reads and writes combined on ${volume.name}.`}
      submitLabel="Save Limits"
      isPending={isLoading}
      onSubmit={save}
    >
      <div className="grid gap-4 sm:grid-cols-2">
        <VolumeIOLimitFields value={draft} onChange={setDraft} autoFocus />
      </div>
    </FormDialogFrame>
  );
}
