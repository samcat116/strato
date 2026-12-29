"use client";

import { ForkFields, forkPayload, type ForkOptions } from "./fork-options";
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
import { useRouter } from "next/navigation";
import {
  Camera,
  CloudUpload,
  Download,
  GitFork,
  History,
  Loader2,
  Trash2,
} from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { DEFAULT_RETENTION, SnapshotRetentionField, retentionSeconds } from "@/components/ui/snapshot-retention-field";
import { Textarea } from "@/components/ui/textarea";
import { sandboxesApi } from "@/lib/api/sandboxes";
import { parseEnv } from "@/lib/env-lines";
import { useSandboxSnapshots } from "@/lib/hooks";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { sandboxCanBeSnapshotted } from "@/lib/sandbox-guards";
import { acceptedMutation, useMutationsStore } from "@/lib/stores/mutations-store";
import { confirmAction } from "@/providers/confirmation-provider";
import type {
  AcceptedMutation,
  Sandbox,
  SandboxSnapshot,
  SandboxSnapshotArtifactKind,
} from "@/types/api";
import { errorMessage } from "@/lib/errors";
import { formatMemory } from "@/lib/format-bytes";
import { toast } from "sonner";

/** What an exported snapshot consists of, by the name its reader would use. */
const SNAPSHOT_FILES: { kind: SandboxSnapshotArtifactKind; label: string }[] = [
  { kind: "memory", label: "Memory" },
  { kind: "vmstate", label: "Device state" },
  { kind: "rootfs", label: "Root filesystem" },
  { kind: "config", label: "Configuration drive" },
];

/** What happens to the sandbox once its snapshot is taken. */
type AfterSnapshot = "resume" | "stop" | "suspend";

/** The most forks one request may create (backend `maxForksPerRequest`). */
const MAX_FORKS = 32;

export function SandboxSnapshotsCard({ sandbox }: { sandbox: Sandbox }) {
  const router = useRouter();
  const { data: snapshots, isLoading, error } = useSandboxSnapshots(sandbox.id);
  const watchMutation = useMutationsStore((state) => state.watch);
  const [showCreate, setShowCreate] = useState(false);
  const [snapshotName, setSnapshotName] = useState("");
  const [afterSnapshot, setAfterSnapshot] = useState<AfterSnapshot>("resume");
  const [keepFor, setKeepFor] = useState(DEFAULT_RETENTION);
  const [selected, setSelected] = useState<SandboxSnapshot | null>(null);
  const [name, setName] = useState("");
  const [copies, setCopies] = useState("1");
  const [options, setOptions] = useState<ForkOptions>({});
  const [forkEnv, setForkEnv] = useState("");
  // A snapshot starts with the sandbox's labels and annotations, and a fork
  // with the snapshot's.
  const metadata = useMetadataDraft(sandbox);
  const forkMetadata = useMetadataDraft();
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
    // Restoring needs the permission on the sandbox and on the snapshot.
    {
      key: "restore",
      action: "sandbox:restore",
      node: { type: "sandbox", id: sandbox.id },
    },
    ...(snapshots ?? []).flatMap((snapshot) => [
      {
        key: `restore:${snapshot.id}`,
        action: "sandbox:restore",
        node: { type: "sandbox_snapshot" as const, id: snapshot.id },
      },
      {
        key: `export:${snapshot.id}`,
        action: "sandbox:export",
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
    metadata.reset(sandbox);
    if (!open) {
      setSnapshotName("");
      setAfterSnapshot("resume");
      setKeepFor(DEFAULT_RETENTION);
    }
  };

  const submitCreate = async () => {
    const changes = metadata.checkedChanges();
    if (!changes) return;
    const trimmedName = snapshotName.trim();
    const payload = {
      name: trimmedName || undefined,
      stop: afterSnapshot !== "resume" || undefined,
      suspend: afterSnapshot === "suspend" || undefined,
      ttlSeconds: retentionSeconds(keepFor),
      ...changes,
    };

    await runCreate({
      intentKey: JSON.stringify(["POST", `/api/sandboxes/${sandbox.id}/snapshots`, payload]),
      request: (idempotencyKey) =>
        sandboxesApi.createSnapshot(sandbox.id, payload, idempotencyKey),
      watch: {
        kind: "create",
        resourceKind: "sandbox_snapshot",
        resourceName: trimmedName || `${sandbox.name} snapshot`,
      },
      errorMessage: "Failed to snapshot sandbox",
      successMessage: {
        resume: `Snapshotting “${sandbox.name}”`,
        stop: `Snapshotting and stopping “${sandbox.name}”`,
        suspend: `Snapshotting and suspending “${sandbox.name}”`,
      }[afterSnapshot],
      onSuccess: () => setCreateOpen(false),
    });
  };

  const beginFork = (snapshot: SandboxSnapshot) => {
    setSelected(snapshot);
    // Names are limited to 128 characters. Spreading the name keeps an emoji
    // at the cut whole.
    setName(`${[...sandbox.name].slice(0, 123).join("")}-fork`);
    setCopies("1");
    setForkEnv("");
    setOptions({});
    forkMetadata.reset(snapshot);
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
        kind: "snapshot_export",
        resourceKind: "sandbox_snapshot",
        resourceName: `${snapshot.name} export`,
      },
      errorMessage: "Failed to export snapshot",
      successMessage: `Exporting snapshot "${snapshot.name}"`,
    });

  const downloadFile = async (
    snapshot: SandboxSnapshot,
    kind: SandboxSnapshotArtifactKind
  ) => {
    try {
      await sandboxesApi.downloadSnapshotArtifact(sandbox.id, snapshot.id, kind);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to download the snapshot file"));
    }
  };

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
        kind: "delete",
        resourceKind: "sandbox_snapshot",
        resourceName: snapshot.name,
      },
      errorMessage: "Failed to delete snapshot",
      successMessage: `Deleting "${snapshot.name}"`,
    });
  };

  const copyCount = Number(copies);
  const copiesAreValid =
    Number.isInteger(copyCount) && copyCount >= 1 && copyCount <= MAX_FORKS;

  const submitFork = async () => {
    const base = name.trim();
    if (!selected || !base || !copiesAreValid) return;

    const changes = forkMetadata.checkedChanges();
    if (!changes) return;
    const env = parseEnv(forkEnv);
    const payload = {
      ...forkPayload(options, copyCount),
      name: base,
      ...(Object.keys(env).length > 0 ? { env } : {}),
      ...changes,
    };
    let others: AcceptedMutation<Sandbox>[] = [];
    await runFork({
      intentKey: JSON.stringify([
        "POST",
        `/api/sandboxes/${sandbox.id}/snapshots/${selected.id}/fork`,
        payload,
      ]),
      request: async (idempotencyKey) => {
        const [first, ...rest] = await sandboxesApi.forkSnapshot(
          sandbox.id, selected.id, payload, idempotencyKey
        );
        others = rest;
        return first;
      },
      watch: {
        kind: "create",
        resourceKind: "sandbox",
        resourceName: payload.forks?.[0].name ?? (copyCount === 1 ? base : `${base}-1`),
      },
      errorMessage: "Failed to fork sandbox",
      successMessage:
        copyCount === 1
          ? `Forking sandbox "${payload.forks?.[0].name ?? base}"`
          : `Forking ${copyCount} sandboxes from "${selected.name}"`,
      onSuccess: (accepted) => {
        for (const other of others) {
          watchMutation(
            acceptedMutation(other, {
              kind: "create",
              resourceKind: "sandbox",
              resourceName: other.resource.name,
            })
          );
        }
        setSelected(null);
        router.push(others.length > 0 ? "/sandboxes" : `/sandboxes/${accepted.resource.id}`);
      },
    });
  };

  return (
    <>
      <Card className="bg-card border-border">
        <CardHeader className="flex flex-row items-center justify-between space-y-0">
          <CardTitle
            className="text-lg font-semibold text-foreground"
            info="The memory, devices and disk, saved together."
          >
            Snapshots
          </CardTitle>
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
                      {snapshot.expiresAt
                        ? ` · Kept until ${formatDateTime(snapshot.expiresAt)}`
                        : ""}
                    </p>
                    <LabelBadges labels={snapshot.labels} />
                  </div>
                  <div className="flex items-center gap-2">
                    <MetadataRowAction
                      target={metadataTargets.sandboxSnapshot(sandbox.id)(snapshot)}
                    />
                    {permissions[`export:${snapshot.id}`] && (
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={
                          snapshot.status !== "ready" || isExporting
                        }
                        onClick={() => exportSnapshot(snapshot)}
                        title="Copy this snapshot to object storage, so that other agents can use it and it survives losing this one"
                      >
                        {exportingId === snapshot.id ? (
                          <Loader2 className="h-4 w-4 animate-spin" />
                        ) : (
                          <CloudUpload className="h-4 w-4" />
                        )}
                        Export
                      </Button>
                    )}
                    {snapshot.exportedAt && permissions[`export:${snapshot.id}`] && (
                      <DropdownMenu>
                        <DropdownMenuTrigger asChild>
                          <Button
                            size="sm"
                            variant="outline"
                            disabled={snapshot.status === "deleting"}
                            title="Download the exported files, which include everything the sandbox had in memory"
                          >
                            <Download />
                            Download
                          </Button>
                        </DropdownMenuTrigger>
                        <DropdownMenuContent align="end">
                          {SNAPSHOT_FILES.map(({ kind, label }) => (
                            <DropdownMenuItem
                              key={kind}
                              onSelect={() => void downloadFile(snapshot, kind)}
                            >
                              {label}
                            </DropdownMenuItem>
                          ))}
                        </DropdownMenuContent>
                      </DropdownMenu>
                    )}
                    {/* A fork gives away what a download does, so it takes
                        the same permission. */}
                    {permissions[`export:${snapshot.id}`] && (
                      <Button
                        size="sm"
                        variant="outline"
                        disabled={snapshot.status !== "ready"}
                        onClick={() => beginFork(snapshot)}
                      >
                        <GitFork className="h-4 w-4" />
                        Fork
                      </Button>
                    )}
                    {permissions.restore && permissions[`restore:${snapshot.id}`] && (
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
        info={`Saves the memory, devices and disk of “${sandbox.name}” as they are now, on this sandbox's agent. Export the snapshot afterward to keep a copy in object storage and use it on other agents.`}
        submitLabel={
          { resume: "Take Snapshot", stop: "Snapshot and Stop", suspend: "Snapshot and Suspend" }[
            afterSnapshot
          ]
        }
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
        <Field
          id="sandbox-snapshot-after"
          label="After the snapshot"
          hint={
            {
              resume:
                sandbox.status === "Running"
                  ? "The sandbox pauses while its state is captured, then goes on."
                  : "The sandbox stays as it is.",
              stop: "The sandbox stays stopped. It keeps its CPU and memory reserved, so it starts again quickly.",
              suspend:
                "The sandbox is saved to disk and gives back its CPU and memory. Starting it, or running a command in it, resumes it.",
            }[afterSnapshot]
          }
        >
          <NativeSelect
            id="sandbox-snapshot-after"
            value={afterSnapshot}
            onChange={(event) => setAfterSnapshot(event.target.value as AfterSnapshot)}
          >
            <option value="resume">
              {sandbox.status === "Running" ? "Resume" : "Leave as it is"}
            </option>
            <option value="stop">Stop</option>
            <option value="suspend">Stop and suspend</option>
          </NativeSelect>
        </Field>
        <SnapshotRetentionField id="sandbox-snapshot-keep" value={keepFor} onChange={setKeepFor} />
        <MetadataFields
          draft={metadata}
          node={projectNode(sandbox.projectId)}
          labels={sandbox.labels}
        />
      </FormDialogFrame>

      <FormDialogFrame
        open={selected != null}
        onOpenChange={(open) => !open && setSelected(null)}
        title="Fork from snapshot"
        size="lg"
        info={
          <>
            Starts new sandboxes from “{selected?.name}”, each with its own identity.{" "}
            {selected?.exportedAt
              ? "They can run on any compatible agent, because the snapshot is exported."
              : "They run on the agent that has the snapshot. Export it to use other agents."}{" "}
            Open TCP connections don&apos;t carry over.
          </>
        }
        submitLabel={copiesAreValid && copyCount > 1 ? `Fork ${copyCount} Sandboxes` : "Fork Sandbox"}
        pendingLabel="Forking…"
        isPending={isForking}
        disabled={!name.trim() || !copiesAreValid}
        onSubmit={() => void submitFork()}
      >
        <div className="grid grid-cols-[1fr_6rem] gap-4">
          <Field
            id="fork-sandbox-name"
            label="Sandbox name"
            hint={copiesAreValid && copyCount > 1 ? `Copies are named ${name.trim() || "name"}-1 to -${copyCount}.` : undefined}
          >
            <Input
              id="fork-sandbox-name"
              value={name}
              onChange={(event) => setName(event.target.value)}
              autoFocus
            />
          </Field>
          <Field
            id="fork-sandbox-copies"
            label="Copies"
            error={copiesAreValid ? null : `1 to ${MAX_FORKS}`}
          >
            <Input
              id="fork-sandbox-copies"
              type="number"
              min={1}
              max={MAX_FORKS}
              value={copies}
              onChange={(event) => setCopies(event.target.value)}
              aria-invalid={!copiesAreValid}
              aria-describedby={copiesAreValid ? undefined : "fork-sandbox-copies-error"}
            />
          </Field>
        </div>
        <Field
          id="fork-sandbox-env"
          label="Environment (optional)"
          info={
            <>
              One <code>KEY=value</code> per line, added to the source&apos;s.
              Commands you run in the fork see them.
            </>
          }
          hint="Doesn't reach the workload that was already running in the snapshot."
        >
          <Textarea
            id="fork-sandbox-env"
            placeholder={"KEY=value\nOTHER=value"}
            value={forkEnv}
            onChange={(event) => setForkEnv(event.target.value)}
            rows={3}
            className="resize-none font-mono text-xs md:text-xs"
          />
        </Field>
        {selected && (
          <ForkFields
            sandbox={sandbox}
            count={copiesAreValid ? copyCount : 0}
            options={options}
            setOptions={setOptions}
          />
        )}
        {selected && (
          <MetadataFields
            columns
            draft={forkMetadata}
            node={projectNode(options.projectId ?? sandbox.projectId)}
            labels={selected.labels}
          />
        )}
      </FormDialogFrame>
    </>
  );
}
