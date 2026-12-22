"use client";

import { useState, type FormEvent } from "react";
import { toast } from "sonner";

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
import { Label } from "@/components/ui/label";
import { Switch } from "@/components/ui/switch";
import { vmsApi } from "@/lib/api/vms";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import type { UpdateVMRequest, VM } from "@/types/api";

const GIB = 1024 ** 3;

interface EditVMDialogProps {
  vm: VM;
  onClose: () => void;
  onSaved: () => void;
}

/** Renames, describes, and resizes a VM. Mount it to open it. */
export function EditVMDialog({ vm, onClose, onSaved }: EditVMDialogProps) {
  const [name, setName] = useState(vm.name);
  const [hostname, setHostname] = useState(vm.hostname ?? "");
  const [description, setDescription] = useState(vm.description ?? "");
  const [cpu, setCPU] = useState(String(vm.cpu));
  const [memory, setMemory] = useState(String(vm.memory / GIB));
  const [metadataEnabled, setMetadataEnabled] = useState(
    vm.metadataEnabled !== false
  );
  const { isLoading, run } = useAcceptedMutation();

  const isRunning = vm.status === "Running";
  // The control plane resizes a VM that is running or at rest, nothing between.
  const canResize =
    isRunning || ["Created", "Shutdown", "Error"].includes(vm.status);
  const supportsMetadata = vm.hypervisorType !== "apple_virtualization";

  // Send only what changed: each field has its own preconditions, so echoing an
  // untouched one could fail an edit that has nothing to do with it.
  const changes: UpdateVMRequest = {};
  if (name.trim() !== vm.name) changes.name = name.trim();
  if (hostname.trim() !== (vm.hostname ?? "")) {
    changes.hostname = hostname.trim();
  }
  if (description.trim() !== (vm.description ?? "")) {
    changes.description = description.trim();
  }
  if (Number(cpu) !== vm.cpu) changes.cpu = Number(cpu);
  const memoryBytes = Math.round(Number(memory) * GIB);
  if (memoryBytes !== vm.memory) changes.memory = memoryBytes;
  if (metadataEnabled !== (vm.metadataEnabled !== false)) {
    changes.metadataEnabled = metadataEnabled;
  }
  const hasChanges = Object.keys(changes).length > 0;

  const handleSubmit = (event: FormEvent) => {
    event.preventDefault();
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
        toast.success(`Resizing ${vm.name}`);
        finish();
      },
      onUnchanged: () => {
        toast.success("VM updated");
        finish();
      },
    });
  };

  return (
    <Dialog open onOpenChange={(open) => !open && !isLoading && onClose()}>
      <DialogContent className="max-h-[90vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Edit VM</DialogTitle>
          <DialogDescription>
            {isRunning
              ? "Changes apply without a restart."
              : "A new size applies the next time the VM starts."}
          </DialogDescription>
        </DialogHeader>
        <form onSubmit={handleSubmit}>
          <fieldset disabled={isLoading} className="min-w-0 space-y-4 py-4">
            <div className="grid gap-4 sm:grid-cols-2">
              <Field id="edit-vm-name" label="Name">
                <Input
                  id="edit-vm-name"
                  value={name}
                  onChange={(event) => setName(event.target.value)}
                  required
                  autoFocus
                />
              </Field>
              <Field
                id="edit-vm-hostname"
                label="Hostname"
                hint="Its name in DNS. Renaming the VM doesn't change it."
              >
                <Input
                  id="edit-vm-hostname"
                  value={hostname}
                  onChange={(event) => setHostname(event.target.value)}
                  required={!!vm.hostname}
                />
              </Field>
            </div>
            <Field id="edit-vm-description" label="Description (optional)">
              <Input
                id="edit-vm-description"
                value={description}
                onChange={(event) => setDescription(event.target.value)}
              />
            </Field>
            <div className="grid gap-4 sm:grid-cols-2">
              <Field
                id="edit-vm-cpu"
                label="CPU cores"
                hint={
                  isRunning
                    ? `Up to ${vm.maxCpu} while running. Stop the VM to go lower or higher.`
                    : undefined
                }
              >
                <Input
                  id="edit-vm-cpu"
                  type="number"
                  min={isRunning ? vm.cpu : 1}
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
                  isRunning
                    ? `Up to ${vm.maxMemory / GIB} GiB while running. Stop the VM to go higher.`
                    : undefined
                }
              >
                <Input
                  id="edit-vm-memory"
                  type="number"
                  step="any"
                  min={0.125}
                  max={isRunning ? vm.maxMemory / GIB : undefined}
                  value={memory}
                  onChange={(event) => setMemory(event.target.value)}
                  disabled={!canResize}
                  required
                />
              </Field>
            </div>
            {!canResize && (
              <p className="text-xs text-muted-foreground">
                CPU and memory can be changed while the VM is running or
                stopped.
              </p>
            )}
            {supportsMetadata && (
              <div className="flex items-center justify-between gap-4 rounded-lg border p-4">
                <div>
                  <Label htmlFor="edit-vm-metadata">Instance metadata</Label>
                  <p className="mt-1 text-xs text-muted-foreground">
                    Let software in the VM read its metadata and identity at
                    169.254.169.254.
                  </p>
                </div>
                <Switch
                  id="edit-vm-metadata"
                  checked={metadataEnabled}
                  onClick={() => setMetadataEnabled((enabled) => !enabled)}
                />
              </div>
            )}
          </fieldset>
          <DialogSubmitFooter
            submitLabel="Save Changes"
            pendingLabel="Saving…"
            isPending={isLoading}
            disabled={!hasChanges}
            onCancel={onClose}
          />
        </form>
      </DialogContent>
    </Dialog>
  );
}
