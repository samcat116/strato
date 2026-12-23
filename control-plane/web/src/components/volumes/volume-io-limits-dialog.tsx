"use client";

import { useState, type FormEvent } from "react";

import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { volumesApi } from "@/lib/api/volumes";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import type { SetVolumeIOLimitsRequest, Volume } from "@/types/api";

const MIB = 1024 ** 2;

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
  const { iopsTotal, bpsTotal } = volume.ioLimits ?? {};
  const [iops, setIOPS] = useState(iopsTotal ? String(iopsTotal) : "");
  const [throughput, setThroughput] = useState(
    bpsTotal ? String(bpsTotal / MIB) : ""
  );
  const { isLoading, run } = useAcceptedMutation();

  const handleSubmit = (event: FormEvent) => {
    event.preventDefault();
    const limits: SetVolumeIOLimitsRequest = {
      ...(iops ? { iopsTotal: Number(iops) } : {}),
      ...(throughput ? { bpsTotal: Math.round(Number(throughput) * MIB) } : {}),
    };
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
    <Dialog open onOpenChange={(open) => !open && !isLoading && onClose()}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>I/O Limits</DialogTitle>
          <DialogDescription>
            Cap reads and writes combined on {volume.name}. Leave a field empty
            for no limit.
          </DialogDescription>
        </DialogHeader>
        <form onSubmit={handleSubmit}>
          <fieldset
            disabled={isLoading}
            className="grid min-w-0 gap-4 py-4 sm:grid-cols-2"
          >
            <Field id="io-limit-iops" label="Operations per second">
              <Input
                id="io-limit-iops"
                type="number"
                min={1}
                value={iops}
                onChange={(event) => setIOPS(event.target.value)}
                placeholder="No limit"
                autoFocus
              />
            </Field>
            <Field id="io-limit-throughput" label="Throughput (MiB/s)">
              <Input
                id="io-limit-throughput"
                type="number"
                step="any"
                // The API's minimum of one byte, so a tiny cap set elsewhere
                // doesn't block editing the other field.
                min={1 / MIB}
                value={throughput}
                onChange={(event) => setThroughput(event.target.value)}
                placeholder="No limit"
              />
            </Field>
          </fieldset>
          <DialogSubmitFooter
            submitLabel="Save Limits"
            pendingLabel="Saving…"
            isPending={isLoading}
            onCancel={onClose}
          />
        </form>
      </DialogContent>
    </Dialog>
  );
}
