"use client";

import { useMemo, useState } from "react";
import Link from "next/link";
import { Loader2, Plus, Unlink } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card,
  CardContent,
  CardHeader,
  CardTitle } from "@/components/ui/card";
import { Field } from "@/components/ui/field";
import { FormDialogFrame } from "@/components/ui/form-dialog";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { Skeleton } from "@/components/ui/skeleton";
import { NativeSelect } from "@/components/ui/native-select";
import { VolumeSize, VolumeStatusBadge } from "@/components/volumes";
import {
  DEFAULT_ATTACHMENT,
  VolumeAttachmentFields,
  sharesEnvironment,
  attachmentOptions,
  isBootOrderError,
} from "@/components/volumes/volume-attachment-fields";
import { volumesApi } from "@/lib/api/volumes";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { useVolumes, useInvalidateVolumes } from "@/lib/hooks/use-volumes";
import type { VM, Volume, VolumeBlockMode } from "@/types/api";

export function VMVolumesCard({ vm }: { vm: VM }) {
  const { data: volumes = [], isLoading } = useVolumes(vm.projectId);
  const invalidateVolumes = useInvalidateVolumes();

  const [attachOpen, setAttachOpen] = useState(false);
  const [attachVolumeId, setAttachVolumeId] = useState("");
  const [attachBlockMode, setAttachBlockMode] = useState<VolumeBlockMode | "">("");
  const [attachment, setAttachment] = useState(DEFAULT_ATTACHMENT);
  const [bootOrderError, setBootOrderError] = useState<string | null>(null);
  const { isLoading: isAttaching, run: runAttach } = useAcceptedMutation();
  const { busyKey: busyVolumeId, run: runDetach } = useAcceptedMutation();

  const attachedVolumes = useMemo(
    () => volumes.filter((v) => v.vmId === vm.id),
    [volumes, vm.id]
  );
  // Attachable means *not attached*, not "observed available" (backend
  // STR-148): a volume still converging is a valid attach target, because the
  // agent sequences the create and the attach itself.
  const availableVolumes = useMemo(
    () => volumes.filter((v) => v.id && !v.vmId && sharesEnvironment(v, vm)),
    [volumes, vm]
  );
  const handleAttach = async () => {
    setBootOrderError(null);
    const attaching = volumes.find((v) => v.id === attachVolumeId);
    const payload = {
      vmId: vm.id,
      blockMode: attachBlockMode || undefined,
      ...attachmentOptions(attachment),
    };
    await runAttach({
      intentKey: JSON.stringify(["POST", `/api/volumes/${attachVolumeId}/attach`, payload]),
      request: (idempotencyKey) =>
        volumesApi.attach(attachVolumeId, payload, idempotencyKey),
      watch: {
        kind: "attach",
        resourceKind: "volume",
        resourceId: attachVolumeId,
        resourceName: attaching?.name ?? "volume",
      },
      errorMessage: "Failed to attach volume",
      onSuccess: () => {
        setAttachOpen(false);
        setAttachVolumeId("");
        setAttachBlockMode("");
        setAttachment(DEFAULT_ATTACHMENT);
        invalidateVolumes();
      },
      onError: (message) => {
        if (!isBootOrderError(message)) return false;
        setBootOrderError(message);
        return true;
      },
    });
  };

  const handleDetach = (volumeId: string, name: string) =>
    runDetach({
      busyKey: volumeId,
      intentKey: JSON.stringify(["POST", `/api/volumes/${volumeId}/detach`, null]),
      request: (idempotencyKey) => volumesApi.detach(volumeId, idempotencyKey),
      watch: {
        kind: "detach",
        resourceKind: "volume",
        resourceId: volumeId,
        resourceName: name,
      },
      errorMessage: "Failed to detach volume",
      onSuccess: () => invalidateVolumes(),
    });

  return (
    <Card className="bg-card border-border">
      <CardHeader className="flex flex-row items-center justify-between space-y-0">
        <CardTitle className="text-lg font-semibold text-foreground">
          Attached Volumes
        </CardTitle>
        <Button
          size="sm"
          variant="outline"
          className="border-input text-foreground/80 hover:bg-accent"
          onClick={() => setAttachOpen(true)}
        >
          <Plus className="h-4 w-4" />
          Attach Volume
        </Button>
      </CardHeader>
      <CardContent>
        {isLoading ? (
          <div className="space-y-2">
            {[...Array(2)].map((_, i) => (
              <Skeleton key={i} className="h-10 w-full bg-muted" />
            ))}
          </div>
        ) : attachedVolumes.length === 0 ? (
          <div className="text-center py-6 text-muted-foreground">
            No volumes attached to this VM.
          </div>
        ) : (
          <Table>
            <TableHeader className="bg-background">
              <TableRow className="border-border hover:bg-transparent">
                <TableHead className="text-muted-foreground font-medium">
                  Device
                </TableHead>
                <TableHead className="text-muted-foreground font-medium">
                  Name
                </TableHead>
                <TableHead className="text-muted-foreground font-medium">
                  Size
                </TableHead>
                <TableHead className="text-muted-foreground font-medium">
                  Status
                </TableHead>
                <TableHead className="text-muted-foreground font-medium text-right">
                  Actions
                </TableHead>
              </TableRow>
            </TableHeader>
            <TableBody className="divide-y divide-border">
              {attachedVolumes.map((volume) => (
                <TableRow
                  key={volume.id}
                  className="border-border hover:bg-accent/60"
                >
                  <TableCell className="text-foreground/80 font-mono text-sm">
                    {volume.deviceName ?? "—"}
                  </TableCell>
                  <TableCell>
                    <Link
                      href="/storage/volumes"
                      className="font-medium text-foreground hover:text-info"
                    >
                      {volume.name}
                    </Link>
                    <AttachmentSummary volume={volume} />
                  </TableCell>
                  <TableCell className="text-foreground/80">
                    <VolumeSize volume={volume} />
                  </TableCell>
                  <TableCell>
                    <VolumeStatusBadge status={volume.status} volumeId={volume.id} />
                  </TableCell>
                  <TableCell className="text-right">
                    <Button
                      size="sm"
                      variant="ghost"
                      className="text-warning hover:text-warning hover:bg-warning/10"
                      onClick={() => handleDetach(volume.id!, volume.name)}
                      disabled={
                        // One detach at a time: a second one started meanwhile
                        // would be dropped as a repeat of the first.
                        volume.status !== "attached" ||
                        busyVolumeId !== null
                      }
                    >
                      {busyVolumeId === volume.id ? (
                        <Loader2 className="h-4 w-4 animate-spin" />
                      ) : (
                        <Unlink className="h-4 w-4" />
                      )}
                    </Button>
                  </TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        )}
      </CardContent>

      <FormDialogFrame
        open={attachOpen}
        onOpenChange={setAttachOpen}
        title={`Attach Volume to ${vm.name}`}
        description={
          vm.environment
            ? `Select an available volume from this VM's project and its ${vm.environment} environment.`
            : "Select an available volume from this VM's project."
        }
        submitLabel="Attach"
        pendingLabel="Attaching…"
        isPending={isAttaching}
        disabled={availableVolumes.length === 0}
        onSubmit={() => void handleAttach()}
      >
        <Field
          id="vmAttachVolume"
          label="Volume"
          hint={
            availableVolumes.length === 0 ? (
              <>
                No available volumes.{" "}
                <Link href="/storage/volumes" className="text-info hover:underline">
                  Create a volume
                </Link>{" "}
                first.
              </>
            ) : undefined
          }
        >
          <NativeSelect
            id="vmAttachVolume"
            value={attachVolumeId}
            onChange={(e) => setAttachVolumeId(e.target.value)}
            disabled={availableVolumes.length === 0}
            required
          >
            <option value="" disabled>
              Select a volume
            </option>
            {availableVolumes.map((volume) => (
              <option key={volume.id} value={volume.id!}>
                {volume.name} ({volume.sizeFormatted})
              </option>
            ))}
          </NativeSelect>
        </Field>
        {vm.hypervisorType !== "firecracker" && (
          <Field
            id="vmAttachBlockMode"
            label="QEMU block I/O mode"
            hint="Direct I/O falls back safely when the concrete attachment does not pass the host capability probe."
          >
            <NativeSelect
              id="vmAttachBlockMode"
              value={attachBlockMode}
              onChange={(event) =>
                setAttachBlockMode(event.target.value as VolumeBlockMode | "")
              }
            >
              <option value="">Use volume setting</option>
              <option value="conservative">Conservative</option>
              <option value="direct">Direct I/O when supported</option>
              <option value="cachedShared">Cached shared base</option>
            </NativeSelect>
          </Field>
        )}
        <VolumeAttachmentFields
          value={attachment}
          onChange={(value) => {
            setAttachment(value);
            setBootOrderError(null);
          }}
          bootOrderError={bootOrderError}
        />
      </FormDialogFrame>
    </Card>
  );
}

/** What the attachment sets beyond the defaults, if anything. */
function AttachmentSummary({ volume }: { volume: Volume }) {
  const parts = [
    volume.bootOrder != null ? `Boot order ${volume.bootOrder}` : null,
    volume.readonly ? "Read-only" : null,
  ].filter(Boolean);
  if (parts.length === 0) return null;
  return <p className="text-xs text-muted-foreground">{parts.join(" · ")}</p>;
}
