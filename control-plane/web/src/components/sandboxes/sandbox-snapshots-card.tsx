"use client";

import { CheckboxField } from "@/components/ui/checkbox-field";
import { Field } from "@/components/ui/field";
import { FormDialogFrame } from "@/components/ui/form-dialog";
import { formatDateTime } from "@/lib/format-time";

import { useState } from "react";
import { useRouter } from "next/navigation";
import {
  Camera,
  CloudUpload,
  GitFork,
  History,
  Loader2,
  Trash2,
} from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { sandboxesApi } from "@/lib/api/sandboxes";
import { useSandboxSnapshots } from "@/lib/hooks";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { sandboxCanBeSnapshotted } from "@/lib/sandbox-guards";
import { useProjectContext } from "@/providers";
import { confirmAction } from "@/providers/confirmation-provider";
import type { Sandbox, SandboxSnapshot } from "@/types/api";
import { formatMemory } from "@/lib/format-bytes";
import { toast } from "sonner";

export function SandboxSnapshotsCard({ sandbox }: { sandbox: Sandbox }) {
  const router = useRouter();
  const { data: snapshots, isLoading, error } = useSandboxSnapshots(sandbox.id);
  const { currentProject } = useProjectContext();
  const [showCreate, setShowCreate] = useState(false);
  const [snapshotName, setSnapshotName] = useState("");
  const [stopAfterSnapshot, setStopAfterSnapshot] = useState(false);
  const [selected, setSelected] = useState<SandboxSnapshot | null>(null);
  const [name, setName] = useState("");
  const { isLoading: isCreating, run: runCreate } = useAcceptedMutation();
  const { isLoading: isForking, run: runFork } = useAcceptedMutation();
  // Each of these runs one request at a time and drops a second one, so its
  // buttons are disabled on every row meanwhile, not just on the busy one.
  const {
    busyKey: exportingId,
    isLoading: isExporting,
    run: runExport,
  } = useAcceptedMutation();
  const { isLoading: isRowBusy, run: runRowAction } = useAcceptedMutation();
  const { permissions } = usePermissions([
    {
      key: "snapshot",
      action: "sandbox:snapshot",
      node: { type: "sandbox", id: sandbox.id },
    },
    ...(snapshots ?? []).flatMap((snapshot) => [
      {
        key: `restore:${snapshot.id}`,
        action: "sandbox:restore",
        node: { type: "sandbox_snapshot" as const, id: snapshot.id },
      },
      {
        key: `delete:${snapshot.id}`,
        action: "sandbox:snapshot",
        node: { type: "sandbox_snapshot" as const, id: snapshot.id },
      },
    ]),
  ]);
  const canSnapshot = sandboxCanBeSnapshotted(sandbox);

  const setCreateOpen = (open: boolean) => {
    setShowCreate(open);
    if (!open) {
      setSnapshotName("");
      setStopAfterSnapshot(false);
    }
  };

  const submitCreate = async () => {
    const trimmedName = snapshotName.trim();
    const payload = {
      name: trimmedName || undefined,
      stop: stopAfterSnapshot || undefined,
    };

    await runCreate({
      intentKey: JSON.stringify(["POST", `/api/sandboxes/${sandbox.id}/snapshots`, payload]),
      request: (idempotencyKey) =>
        sandboxesApi.createSnapshot(sandbox.id, payload, idempotencyKey),
      watch: {
        snapshot: true,
        kind: "create",
        resourceKind: "sandbox_snapshot",
        resourceName: trimmedName || `${sandbox.name} snapshot`,
      },
      errorMessage: "Failed to snapshot sandbox",
      successMessage: stopAfterSnapshot
        ? `Snapshotting and stopping “${sandbox.name}”`
        : `Snapshotting “${sandbox.name}”`,
      onSuccess: () => setCreateOpen(false),
    });
  };

  const beginFork = (snapshot: SandboxSnapshot) => {
    setSelected(snapshot);
    setName(`${sandbox.name}-fork`);
  };

  // Export records that the snapshot's artifacts should also exist in
  // control-plane object storage (issue #428): the checkpoint survives agent
  // loss and becomes eligible for cross-agent restore and fork. A placement
  // fact rather than a command since STR-150 — the owning agent converges by
  // uploading, and the snapshot stays unconverged until every artifact lands.
  const exportSnapshot = (snapshot: SandboxSnapshot) =>
    runExport({
      busyKey: snapshot.id,
      intentKey: JSON.stringify(["POST", `/api/sandboxes/${sandbox.id}/snapshots/${snapshot.id}/export`, null]),
      request: (idempotencyKey) =>
        sandboxesApi.exportSnapshot(sandbox.id, snapshot.id, idempotencyKey),
      watch: {
        snapshot: true,
        kind: "snapshot_export",
        resourceKind: "sandbox_snapshot",
        resourceName: `${snapshot.name} export`,
      },
      errorMessage: "Failed to export snapshot",
      successMessage: `Exporting snapshot "${snapshot.name}"`,
    });

  // A restore acts on the sandbox, so it is watched as a sandbox mutation; the
  // snapshot itself does not change.
  const restoreSnapshot = async (snapshot: SandboxSnapshot) => {
    const confirmed = await confirmAction({
      title: "Restore snapshot",
      description: `Rewind "${sandbox.name}" to "${snapshot.name}"? Everything since then, in memory and on disk, is lost.`,
      confirmLabel: "Restore",
    });
    if (!confirmed) return;
    await runRowAction({
      intentKey: JSON.stringify(["POST", `/api/sandboxes/${sandbox.id}/snapshots/${snapshot.id}/restore`, null]),
      request: (idempotencyKey) =>
        sandboxesApi.restoreSnapshot(sandbox.id, snapshot.id, idempotencyKey),
      watch: {
        kind: "restore",
        resourceKind: "sandbox",
        resourceName: sandbox.name,
      },
      errorMessage: "Failed to restore snapshot",
      successMessage: `Restoring "${snapshot.name}"`,
    });
  };

  const deleteSnapshot = async (snapshot: SandboxSnapshot) => {
    const confirmed = await confirmAction({
      title: "Delete snapshot",
      description: `Delete "${snapshot.name}"${snapshot.exportedAt ? " and its exported copy" : ""}? This can't be undone.`,
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    await runRowAction({
      intentKey: JSON.stringify(["DELETE", `/api/sandboxes/${sandbox.id}/snapshots/${snapshot.id}`, null]),
      request: (idempotencyKey) =>
        sandboxesApi.deleteSnapshot(sandbox.id, snapshot.id, idempotencyKey),
      watch: {
        snapshot: true,
        kind: "delete",
        resourceKind: "sandbox_snapshot",
        resourceName: snapshot.name,
      },
      errorMessage: "Failed to delete snapshot",
      successMessage: `Deleting "${snapshot.name}"`,
    });
  };

  const submitFork = async () => {
    if (!selected || !name.trim()) return;

    // A fork stays with its source sandbox by default. In particular, a
    // networked snapshot cannot silently follow the header switcher into a
    // different project without also naming a new network.
    const projectId = sandbox.projectId ?? currentProject?.id;
    if (!projectId) {
      toast.error("Select a project first");
      return;
    }

    // A fork is an ordinary sandbox create, so it answers with the new
    // sandbox rather than an operation.
    const payload = {
      name: name.trim(),
      restoreFrom: selected.id,
      projectId,
    };
    await runFork({
      intentKey: JSON.stringify(["POST", "/api/sandboxes", payload]),
      request: (idempotencyKey) => sandboxesApi.create(payload, idempotencyKey),
      watch: {
        kind: "create",
        resourceKind: "sandbox",
        resourceName: name.trim(),
      },
      errorMessage: "Failed to fork sandbox",
      successMessage: `Forking sandbox "${name.trim()}"`,
      onSuccess: (accepted) => {
        setSelected(null);
        router.push(`/sandboxes/${accepted.resource.id}`);
      },
    });
  };

  return (
    <>
      <Card className="bg-card border-border">
        <CardHeader className="flex flex-row items-center justify-between space-y-0">
          <div>
            <CardTitle className="text-lg font-semibold text-foreground">
              Snapshots
            </CardTitle>
            <p className="mt-1 text-sm text-muted-foreground">
              Memory, device state, and the root filesystem captured together.
            </p>
          </div>
          {permissions.snapshot && (
            <Button
              size="sm"
              disabled={!canSnapshot}
              onClick={() => setCreateOpen(true)}
              title={
                canSnapshot
                  ? "Capture the sandbox's current state"
                  : "Wait for an agent to place and confirm the sandbox before taking a snapshot"
              }
            >
              <Camera className="h-4 w-4" />
              Take Snapshot
            </Button>
          )}
        </CardHeader>
        <CardContent>
          {isLoading ? (
            <div className="flex items-center gap-2 text-sm text-muted-foreground">
              <Loader2 className="h-4 w-4 animate-spin" />
              Loading snapshots…
            </div>
          ) : error ? (
            <p className="text-sm text-destructive">Failed to load snapshots.</p>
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
                          snapshot.status === "ready" ? "default" : "secondary"
                        }
                      >
                        {snapshot.status}
                      </Badge>
                      {snapshot.exportedAt && (
                        <Badge variant="outline">exported</Badge>
                      )}
                    </div>
                    <p className="mt-1 text-xs text-muted-foreground">
                      {snapshot.size != null
                        ? formatMemory(snapshot.size)
                        : "Size pending"}
                      {snapshot.createdAt
                        ? ` · ${formatDateTime(snapshot.createdAt)}`
                        : ""}
                      {snapshot.cpuTemplate
                        ? ` · ${snapshot.cpuTemplate} template`
                        : ""}
                    </p>
                  </div>
                  <div className="flex items-center gap-2">
                    <Button
                      size="sm"
                      variant="outline"
                      disabled={
                        snapshot.status !== "ready" || isExporting
                      }
                      onClick={() => exportSnapshot(snapshot)}
                      title="Copy this snapshot to object storage so it survives agent loss and can restore or fork on other agents"
                    >
                      {exportingId === snapshot.id ? (
                        <Loader2 className="h-4 w-4 animate-spin" />
                      ) : (
                        <CloudUpload className="h-4 w-4" />
                      )}
                      Export
                    </Button>
                    <Button
                      size="sm"
                      variant="outline"
                      disabled={snapshot.status !== "ready"}
                      onClick={() => beginFork(snapshot)}
                    >
                      <GitFork className="h-4 w-4" />
                      Fork
                    </Button>
                    {permissions[`restore:${snapshot.id}`] && (
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={
                          snapshot.status !== "ready" || isRowBusy
                        }
                        onClick={() => void restoreSnapshot(snapshot)}
                        title="Rewind this sandbox to the snapshot"
                      >
                        <History />
                        Restore
                      </Button>
                    )}
                    {permissions[`delete:${snapshot.id}`] && (
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={
                          snapshot.status === "creating" || isRowBusy
                        }
                        onClick={() => void deleteSnapshot(snapshot)}
                        aria-label={`Delete snapshot ${snapshot.name}`}
                        title="Delete snapshot"
                      >
                        <Trash2 />
                      </Button>
                    )}
                  </div>
                </div>
              ))}
            </div>
          ) : (
            <p className="text-sm text-muted-foreground">
              No snapshots yet.
            </p>
          )}
        </CardContent>
      </Card>

      <FormDialogFrame
        open={showCreate}
        onOpenChange={setCreateOpen}
        title="Take a snapshot"
        description={`Capture “${sandbox.name}” as it is now, including its memory, device state, and root filesystem.`}
        submitLabel={stopAfterSnapshot ? "Snapshot and Stop" : "Take Snapshot"}
        pendingLabel="Starting…"
        isPending={isCreating}
        onSubmit={() => void submitCreate()}
      >
        <Field id="sandbox-snapshot-name" label="Name (optional)">
          <Input
            id="sandbox-snapshot-name"
            value={snapshotName}
            onChange={(event) => setSnapshotName(event.target.value)}
            placeholder="before-upgrade"
            autoFocus
          />
        </Field>
        <CheckboxField
          id="sandbox-snapshot-stop"
          label="Stop after snapshot"
          hint="Leave the sandbox stopped after its state is captured. Otherwise it resumes automatically."
          checked={stopAfterSnapshot}
          onCheckedChange={setStopAfterSnapshot}
        />
        <p className="text-xs text-muted-foreground">
          The snapshot starts on this sandbox&apos;s agent. Export it afterward
          to keep a copy in object storage and use it on other compatible
          agents.
        </p>
      </FormDialogFrame>

      <FormDialogFrame
        open={selected != null}
        onOpenChange={(open) => !open && setSelected(null)}
        title="Fork from snapshot"
        description={`Create a running sandbox from “${selected?.name}” with a new identity in the source sandbox's project.`}
        submitLabel="Fork Sandbox"
        pendingLabel="Forking…"
        isPending={isForking}
        disabled={!name.trim()}
        onSubmit={() => void submitFork()}
      >
        <Field
          id="fork-sandbox-name"
          label="Sandbox name"
          hint={`${
            selected?.exportedAt
              ? "The fork can restore on any compatible agent (the snapshot is exported)."
              : "The fork is restored on the agent that stores this snapshot; export the snapshot to fan out across agents."
          } Open TCP connections from the source are not portable.`}
        >
          <Input
            id="fork-sandbox-name"
            value={name}
            onChange={(event) => setName(event.target.value)}
            autoFocus
          />
        </Field>
      </FormDialogFrame>
    </>
  );
}
