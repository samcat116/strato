"use client";

import { confirmAction } from "@/providers/confirmation-provider";
import {
  LabelBadges,
  MetadataFields,
  MetadataRowAction,
  metadataTargets,
  projectNode,
  useMetadataDraft,
} from "@/components/metadata";
import { Field } from "@/components/ui/field";
import { FormDialogFrame } from "@/components/ui/form-dialog";
import { formatDateTime } from "@/lib/format-time";

import { useState } from "react";
import { Camera, History, Loader2, Trash2 } from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { DEFAULT_RETENTION, SnapshotRetentionField, retentionSeconds } from "@/components/ui/snapshot-retention-field";
import { vmsApi } from "@/lib/api/vms";
import { formatMemory } from "@/lib/format-bytes";
import { useVMSnapshots } from "@/lib/hooks";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import type { VM, VMSnapshot } from "@/types/api";

/**
 * Full-VM checkpoints (issue #564): guest memory, device state, and disks
 * captured at one instant. Distinct from the disk-only volume snapshots in
 * `VMVolumesCard` — restoring one rewinds the running machine, processes and
 * all.
 */
export function VMSnapshotsCard({ vm }: { vm: VM }) {
  const { data: snapshots, isLoading, error } = useVMSnapshots(vm.id);
  const { isLoading: isCreating, run: runCreate } = useAcceptedMutation();
  // Restore and delete share one hook instance, which runs one request at a time
  // and drops a second one, so every row's buttons are disabled meanwhile.
  const { busyKey: busyId, run: runRowAction } = useAcceptedMutation();
  const [showCreate, setShowCreate] = useState(false);
  const [name, setName] = useState("");
  const [keepFor, setKeepFor] = useState(DEFAULT_RETENTION);
  // A checkpoint starts with the VM's labels and annotations.
  const metadata = useMetadataDraft(vm);

  // A checkpoint captures live machine state, so there has to be some: a
  // shut-down VM has no QEMU process to read memory from. The server enforces
  // this too; disabling the button explains it before the round trip.
  const supportsCheckpoints = vm.hypervisorType !== "apple_virtualization";
  const unsupportedMessage = "Checkpoints are not supported by Apple Virtualization.";
  const canCheckpoint = supportsCheckpoints && (vm.status === "Running" || vm.status === "Paused");

  const setCreateOpen = (open: boolean) => {
    setShowCreate(open);
    metadata.reset(vm);
    if (!open) {
      setName("");
      setKeepFor(DEFAULT_RETENTION);
    }
  };

  const submitCreate = async () => {
    const changes = metadata.checkedChanges();
    if (!changes) return;
    const trimmed = name.trim();
    const payload = {
      name: trimmed || undefined,
      ttlSeconds: retentionSeconds(keepFor),
      ...changes,
    };
    await runCreate({
      intentKey: JSON.stringify(["POST", `/api/vms/${vm.id}/snapshots`, payload]),
      request: (idempotencyKey) =>
        vmsApi.createSnapshot(vm.id, payload, idempotencyKey),
      watch: {
        kind: "create",
        resourceKind: "vm_checkpoint",
        resourceName: trimmed || `${vm.name} checkpoint`,
      },
      errorMessage: "Failed to checkpoint VM",
      successMessage: "Checkpointing VM",
      onSuccess: () => setCreateOpen(false),
    });
  };

  const restoreCheckpoint = async (snapshot: VMSnapshot) => {
    const confirmed = await confirmAction({
      title: "Restore from checkpoint",
      description: `“${snapshot.name}” replaces the VM's current memory and disks. Everything since the checkpoint is lost, and open network connections break.`,
      confirmLabel: "Restore",
    });
    if (!confirmed) return;
    // A restore acts on the VM, so it is watched as a VM mutation — the
    // checkpoint itself does not change (backend STR-151).
    await runRowAction({
      busyKey: snapshot.id,
      intentKey: JSON.stringify(["POST", `/api/vms/${vm.id}/snapshots/${snapshot.id}/restore`, null]),
      request: (idempotencyKey) =>
        vmsApi.restoreSnapshot(vm.id, snapshot.id, idempotencyKey),
      watch: {
        kind: "restore",
        resourceKind: "virtual_machine",
        resourceName: vm.name,
      },
      errorMessage: "Failed to restore checkpoint",
      successMessage: `Restoring “${snapshot.name}”`,
    });
  };

  const deleteCheckpoint = async (snapshot: VMSnapshot) => {
    const confirmed = await confirmAction({
      title: "Delete checkpoint",
      description: `“${snapshot.name}” is removed from the VM's disks for good. There is no other copy.`,
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    await runRowAction({
      busyKey: snapshot.id,
      intentKey: JSON.stringify(["DELETE", `/api/vms/${vm.id}/snapshots/${snapshot.id}`, null]),
      request: (idempotencyKey) =>
        vmsApi.deleteSnapshot(vm.id, snapshot.id, idempotencyKey),
      watch: {
        kind: "delete",
        resourceKind: "vm_checkpoint",
        resourceName: snapshot.name,
      },
      errorMessage: "Failed to delete checkpoint",
      successMessage: `Deleting “${snapshot.name}”`,
    });
  };

  return (
    <>
      <Card className="bg-card border-border">
        <CardHeader className="flex flex-row items-center justify-between space-y-0">
          <CardTitle
            className="text-lg font-semibold text-foreground"
            info="The memory, devices and disks, saved together. Restoring one takes the VM back to that moment."
          >
            Checkpoints
          </CardTitle>
          <Button
            size="sm"
            disabled={!canCheckpoint}
            onClick={() => setCreateOpen(true)}
            title={
              !supportsCheckpoints
                ? unsupportedMessage
                : canCheckpoint
                  ? "Capture the VM's current memory and disk state"
                  : "The VM must be running or paused to be checkpointed"
            }
          >
            <Camera className="h-4 w-4" />
            Checkpoint
          </Button>
        </CardHeader>
        <CardContent>
          {isLoading ? (
            <div className="flex items-center gap-2 text-sm text-muted-foreground">
              <Loader2 className="h-4 w-4 animate-spin" />
              Loading checkpoints…
            </div>
          ) : error ? (
            <p className="text-sm text-destructive">Failed to load checkpoints.</p>
          ) : snapshots?.length ? (
            <div className="divide-y divide-border">
              {snapshots.map((snapshot) => (
                <div
                  key={snapshot.id}
                  className="flex items-center justify-between gap-4 py-4 first:pt-0 last:pb-0"
                >
                  <div className="min-w-0">
                    <div className="flex items-center gap-2">
                      <p className="font-medium text-foreground truncate">
                        {snapshot.name}
                      </p>
                      <Badge
                        variant={
                          snapshot.status === "ready"
                            ? "default"
                            : snapshot.status === "error"
                              ? "destructive"
                              : "secondary"
                        }
                      >
                        {snapshot.status}
                      </Badge>
                    </div>
                    <p className="mt-1 text-xs text-muted-foreground">
                      {snapshot.size != null
                        ? formatMemory(snapshot.size)
                        : "Size pending"}
                      {snapshot.createdAt
                        ? ` · ${formatDateTime(snapshot.createdAt)}`
                        : ""}
                      {snapshot.qemuVersion
                        ? ` · QEMU ${snapshot.qemuVersion}`
                        : ""}
                      {snapshot.expiresAt
                        ? ` · Kept until ${formatDateTime(snapshot.expiresAt)}`
                        : ""}
                    </p>
                    <LabelBadges labels={snapshot.labels} />
                    {snapshot.errorMessage && (
                      <p className="mt-1 text-xs text-destructive">
                        {snapshot.errorMessage}
                      </p>
                    )}
                  </div>
                  <div className="flex items-center gap-2">
                    <MetadataRowAction target={metadataTargets.vmSnapshot(vm.id)(snapshot)} />
                    <Button
                      size="sm"
                      variant="outline"
                      disabled={
                        !supportsCheckpoints || snapshot.status !== "ready" || busyId !== null
                      }
                      onClick={() => void restoreCheckpoint(snapshot)}
                    >
                      <History className="h-4 w-4" />
                      Restore
                    </Button>
                    <Button
                      size="sm"
                      variant="outline"
                      disabled={
                        snapshot.status === "creating" || busyId !== null
                      }
                      onClick={() => void deleteCheckpoint(snapshot)}
                      aria-label={`Delete checkpoint ${snapshot.name}`}
                    >
                      {busyId === snapshot.id ? (
                        <Loader2 className="h-4 w-4 animate-spin" />
                      ) : (
                        <Trash2 className="h-4 w-4" />
                      )}
                    </Button>
                  </div>
                </div>
              ))}
            </div>
          ) : (
            <p className="text-sm text-muted-foreground">
              {supportsCheckpoints ? "No checkpoints yet." : unsupportedMessage}
            </p>
          )}
        </CardContent>
      </Card>

      <FormDialogFrame
        open={showCreate}
        onOpenChange={setCreateOpen}
        title="Checkpoint this VM"
        info={`Saves the memory, devices and disks of “${vm.name}” as they are now. The VM only pauses while they are written.`}
        submitLabel="Create Checkpoint"
        pendingLabel="Creating…"
        isPending={isCreating}
        onSubmit={() => void submitCreate()}
      >
        <Field
          id="vm-checkpoint-name"
          label="Name (optional)"
          hint="Can't be moved to another host."
          info="The checkpoint is stored inside this VM's disks, on the agent it runs on."
        >
          <Input
            id="vm-checkpoint-name"
            value={name}
            onChange={(event) => setName(event.target.value)}
            placeholder="before-upgrade"
            autoFocus
          />
        </Field>
        <SnapshotRetentionField id="vm-checkpoint-keep" value={keepFor} onChange={setKeepFor} />
        <MetadataFields
          draft={metadata}
          node={projectNode(vm.projectId)}
          labels={vm.labels}
        />
      </FormDialogFrame>
    </>
  );
}
