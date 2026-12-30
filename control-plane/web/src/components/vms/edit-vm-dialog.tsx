"use client";

import { useState } from "react";
import { toast } from "sonner";

import { Field } from "@/components/ui/field";
import { FormDialogFrame } from "@/components/ui/form-dialog";
import { WithInfo } from "@/components/ui/info-tip";
import { Input, noAutofill } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import {
  cpuTypeInfo,
  HOST_CPU_TYPE,
  VMCPUTypeSelect,
} from "@/components/vms/vm-cpu-type-select";
import { vmsApi } from "@/lib/api/vms";
import { changedFields } from "@/lib/changed-fields";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { cn } from "@/lib/utils";
import type { UpdateVMRequest, VM } from "@/types/api";

const GIB = 1024 ** 3;
// The API accepts any positive size up to 64 TiB. A higher minimum here would
// block every edit of a VM that is already smaller.
const MIN_MEMORY_GIB = 1 / GIB;
const MAX_MEMORY_GIB = 64 * 1024;
// The API's floor, below which a guest might not stay up.
const MIN_MEMORY_LIMIT_GIB = 1 / 8;

interface EditVMDialogProps {
  vm: VM;
  onClose: () => void;
  onSaved: () => void;
}

/** Renames, describes, and resizes a VM. */
export function EditVMDialog({ vm, onClose, onSaved }: EditVMDialogProps) {
  const [initial] = useState({
    name: vm.name,
    hostname: vm.hostname ?? "",
    description: vm.description ?? "",
    cpu: vm.cpu,
    memory: vm.memory,
    balloonTarget: vm.balloonTarget ?? null,
    metadataEnabled: vm.metadataEnabled !== false,
    cpuType: vm.cpuType ?? HOST_CPU_TYPE,
  });
  const [name, setName] = useState(initial.name);
  const [hostname, setHostname] = useState(initial.hostname);
  const [description, setDescription] = useState(initial.description);
  const [cpu, setCPU] = useState(String(initial.cpu));
  const [memory, setMemory] = useState(String(initial.memory / GIB));
  const [memoryLimit, setMemoryLimit] = useState(
    initial.balloonTarget === null ? "" : String(initial.balloonTarget / GIB)
  );
  const [metadataEnabled, setMetadataEnabled] = useState(
    initial.metadataEnabled
  );
  const [cpuType, setCPUType] = useState(initial.cpuType);
  const { isLoading, run } = useAcceptedMutation();

  const isRunning = vm.status === "Running";
  const isApple = vm.hypervisorType === "apple_virtualization";
  // The control plane resizes a VM that is running or at rest, nothing between.
  // Apple Virtualization can't resize one that is running.
  const resizableStatuses = isApple
    ? ["Created", "Shutdown"]
    : ["Running", "Created", "Shutdown", "Error"];
  const canResize = resizableStatuses.includes(vm.status);
  const resizesLive = isRunning && canResize;
  const supportsMetadata = !isApple;
  const isQEMU = (vm.hypervisorType ?? "qemu") === "qemu";
  // Only the QEMU backend can take memory back from a guest.
  const supportsMemoryLimit = isQEMU;
  // A guest's CPU can't change under it.
  const canChangeCPUType = ["Created", "Shutdown"].includes(vm.status);

  // Send only what changed: each field has its own preconditions, so echoing an
  // untouched one could fail an edit that has nothing to do with it.
  const changes: UpdateVMRequest = changedFields(initial, {
    name: name.trim(),
    hostname: hostname.trim(),
    description: description.trim(),
    cpu: Number(cpu),
    memory: Math.round(Number(memory) * GIB),
    // `null` clears the limit, where leaving the field out keeps it.
    balloonTarget: memoryLimit ? Math.round(Number(memoryLimit) * GIB) : null,
    metadataEnabled,
    cpuType,
  });
  const hasChanges = Object.keys(changes).length > 0;

  const save = () => {
    const finish = () => {
      onSaved();
      onClose();
    };
    void run<VM>({
      intentKey: JSON.stringify(["PUT", `/api/vms/${vm.id}`, changes]),
      request: (idempotencyKey) => vmsApi.update(vm.id, changes, idempotencyKey),
      watch: {
        kind: "resize",
        resourceKind: "virtual_machine",
        resourceName: vm.name,
      },
      errorMessage: "Failed to update VM",
      onSuccess: () => {
        toast.success(
          "cpu" in changes || "memory" in changes
            ? `Resizing ${vm.name}`
            : "balloonTarget" in changes
              ? `Changing the memory limit of ${vm.name}`
              : `Changing the CPU type of ${vm.name}`
        );
        finish();
      },
      onUnchanged: () => {
        toast.success("VM updated");
        finish();
      },
    });
  };

  return (
    <FormDialogFrame
      open
      onOpenChange={(open) => !open && onClose()}
      title="Edit VM"
      description={
        isRunning
          ? "Changes apply without a restart."
          : "A new size or CPU type applies the next time the VM starts."
      }
      submitLabel="Save Changes"
      isPending={isLoading}
      disabled={!hasChanges}
      onSubmit={save}
      size="lg"
    >
      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="edit-vm-name" label="Name">
          <Input
            id="edit-vm-name"
            {...noAutofill}
            value={name}
            onChange={(event) => setName(event.target.value)}
            required
            autoFocus
          />
        </Field>
        <Field
          id="edit-vm-hostname"
          label="Hostname"
          info="Its name in DNS. Renaming the VM doesn't change it."
        >
          <Input
            id="edit-vm-hostname"
            {...noAutofill}
            value={hostname}
            onChange={(event) => setHostname(event.target.value)}
            required={!!vm.hostname}
          />
        </Field>
      </div>
      <Field id="edit-vm-description" label="Description (optional)">
        <Input
          id="edit-vm-description"
          {...noAutofill}
          value={description}
          onChange={(event) => setDescription(event.target.value)}
        />
      </Field>
      <div className={cn("grid gap-4", isQEMU ? "sm:grid-cols-3" : "sm:grid-cols-2")}>
        <Field
          id="edit-vm-cpu"
          label="CPU cores"
          hint={
            resizesLive
              ? `Up to ${vm.maxCpu} while running. Stop the VM to go lower or higher.`
              : undefined
          }
        >
          <Input
            id="edit-vm-cpu"
            type="number"
            min={isRunning ? initial.cpu : 1}
            max={isRunning ? vm.maxCpu : undefined}
            value={cpu}
            onChange={(event) => setCPU(event.target.value)}
            disabled={!canResize}
            required
          />
        </Field>
        <Field
          id="edit-vm-memory"
          label="Memory (GiB)"
          hint={
            resizesLive
              ? `Up to ${vm.maxMemory / GIB} GiB while running. Stop the VM to go higher.`
              : undefined
          }
        >
          <Input
            id="edit-vm-memory"
            type="number"
            step="any"
            min={MIN_MEMORY_GIB}
            max={isRunning ? vm.maxMemory / GIB : MAX_MEMORY_GIB}
            value={memory}
            onChange={(event) => setMemory(event.target.value)}
            disabled={!canResize}
            required
          />
        </Field>
        {isQEMU && (
          <Field
            id="edit-vm-cpu-type"
            label="CPU type"
            hint={
              canChangeCPUType
                ? undefined
                : "Stop the VM to change its CPU type."
            }
            info={cpuTypeInfo(cpuType)}
          >
            <VMCPUTypeSelect
              id="edit-vm-cpu-type"
              projectId={vm.projectId}
              value={cpuType}
              onValueChange={setCPUType}
              disabled={!canChangeCPUType}
            />
          </Field>
        )}
      </div>
      {supportsMemoryLimit && (
        <Field
          id="edit-vm-memory-limit"
          label="Memory limit (GiB, optional)"
          hint="Takes memory back from the running VM."
          info="The VM keeps at most this much. Quota still counts all of its memory. Leave it blank to give the memory back."
        >
          <Input
            id="edit-vm-memory-limit"
            type="number"
            step="any"
            min={MIN_MEMORY_LIMIT_GIB}
            max={memory}
            placeholder="No limit"
            value={memoryLimit}
            onChange={(event) => setMemoryLimit(event.target.value)}
            disabled={!canResize}
          />
        </Field>
      )}
      {!canResize && (
        <p className="text-xs text-muted-foreground">
          {isApple
            ? "Shut the VM down to change its CPU or memory."
            : "CPU and memory can be changed while the VM is running or stopped."}
        </p>
      )}
      {supportsMetadata && (
        <div className="flex items-center justify-between gap-4 rounded-lg border p-4">
          <WithInfo
            label="Instance metadata"
            info="Lets software in the VM read its metadata and identity at fd00:ec2::254, or 169.254.169.254 over IPv4."
          >
            <Label htmlFor="edit-vm-metadata">Instance metadata</Label>
          </WithInfo>
          <Switch
            id="edit-vm-metadata"
            checked={metadataEnabled}
            onClick={() => setMetadataEnabled((enabled) => !enabled)}
          />
        </div>
      )}
    </FormDialogFrame>
  );
}
