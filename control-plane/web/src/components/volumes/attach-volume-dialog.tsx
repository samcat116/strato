"use client";

import { useMemo, useState } from "react";
import { Field } from "@/components/ui/field";
import { FormDialogFrame } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { volumesApi } from "@/lib/api/volumes";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { useVMs } from "@/lib/hooks/use-vms";
import type { Volume } from "@/types/api";
import {
  DEFAULT_ATTACHMENT,
  VolumeAttachmentFields,
  sharesEnvironment,
  attachmentOptions,
  isBootOrderError,
} from "./volume-attachment-fields";

interface AttachVolumeDialogProps {
  volume: Volume;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onSuccess?: () => void;
}

// The name reaches a hypervisor as an object id, so the API refuses anything
// outside this charset with a 400. Mirrored here to answer before the round
// trip; the server rule is the one that counts.
const DEVICE_NAME_PATTERN = "[A-Za-z0-9][A-Za-z0-9._-]{0,31}";

export function AttachVolumeDialog({
  volume,
  open,
  onOpenChange,
  onSuccess,
}: AttachVolumeDialogProps) {
  const { isLoading, run } = useAcceptedMutation();
  const [vmId, setVmId] = useState("");
  const [deviceName, setDeviceName] = useState("");
  const [attachment, setAttachment] = useState(DEFAULT_ATTACHMENT);
  const [bootOrderError, setBootOrderError] = useState<string | null>(null);
  const { data: vms, isLoading: vmsLoading } = useVMs();

  // Volumes can only attach to VMs in the same project and environment
  const candidateVMs = useMemo(
    () =>
      (vms ?? []).filter(
        (vm) =>
          (!volume.projectId || vm.projectId === volume.projectId) &&
          sharesEnvironment(volume, vm)
      ),
    [vms, volume]
  );
  const noVMs = !vmsLoading && candidateVMs.length === 0;

  const attach = () => {
    setBootOrderError(null);
    // Accepted, not performed: MutationWatcher toasts once the agent has
    // actually presented the disk (backend STR-148).
    const payload = {
      vmId,
      deviceName: deviceName.trim() || undefined,
      ...attachmentOptions(attachment),
    };
    void run({
      intentKey: JSON.stringify(["POST", `/api/volumes/${volume.id}/attach`, payload]),
      request: (idempotencyKey) =>
        volumesApi.attach(volume.id!, payload, idempotencyKey),
      watch: {
        kind: "attach",
        resourceKind: "volume",
        resourceId: volume.id!,
        resourceName: volume.name,
      },
      errorMessage: "Failed to attach volume",
      onSuccess: () => {
        onOpenChange(false);
        onSuccess?.();
        setVmId("");
        setDeviceName("");
        setAttachment(DEFAULT_ATTACHMENT);
      },
      onError: (message) => {
        if (!isBootOrderError(message)) return false;
        setBootOrderError(message);
        return true;
      },
    });
  };

  return (
    <FormDialogFrame
      open={open}
      onOpenChange={onOpenChange}
      title={`Attach ${volume.name}`}
      description="Attach this volume to a virtual machine as an additional disk."
      submitLabel="Attach"
      pendingLabel="Attaching…"
      isPending={isLoading}
      disabled={candidateVMs.length === 0}
      onSubmit={attach}
    >
      <Field
        id="attachVm"
        label="Virtual Machine"
        hint={
          noVMs
            ? volume.environment
              ? `This volume's project has no VMs in ${volume.environment}, the volume's environment.`
              : "This volume's project has no VMs."
            : undefined
        }
      >
        <NativeSelect
          id="attachVm"
          value={vmId}
          onChange={(event) => setVmId(event.target.value)}
          disabled={candidateVMs.length === 0}
          required
        >
          <option value="" disabled>
            {vmsLoading ? "Loading VMs…" : "Select a VM"}
          </option>
          {candidateVMs.map((vm) => (
            <option key={vm.id} value={vm.id}>
              {vm.name} ({vm.status})
            </option>
          ))}
        </NativeSelect>
      </Field>
      <Field
        id="attachDeviceName"
        label="Device Name (optional)"
        hint="Must be unique on the VM. Letters, digits, '.', '_' and '-', up to 32 characters."
      >
        <Input
          id="attachDeviceName"
          placeholder="Auto-assigned (disk0, disk1, ...)"
          value={deviceName}
          onChange={(event) => setDeviceName(event.target.value)}
          pattern={DEVICE_NAME_PATTERN}
          title="Letters, digits, '.', '_' and '-', starting with a letter or digit (max 32 characters)"
        />
      </Field>
      <VolumeAttachmentFields
        value={attachment}
        onChange={(value) => {
          setAttachment(value);
          setBootOrderError(null);
        }}
        bootOrderError={bootOrderError}
      />
    </FormDialogFrame>
  );
}
