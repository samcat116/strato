"use client";

import { useEffect, useRef, useState } from "react";
import Link from "next/link";
import { ArrowRightLeft, Loader2 } from "lucide-react";
import { toast } from "sonner";

import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { Field } from "@/components/ui/field";
import { FormDialogFrame } from "@/components/ui/form-dialog";
import { NativeSelect } from "@/components/ui/native-select";
import { errorMessage } from "@/lib/errors";
import { formatMemory } from "@/lib/format-bytes";
import { formatDateTime } from "@/lib/format-time";
import {
  isMoveActive,
  useAgents,
  useCancelVMMigration,
  useInvalidateVMs,
  useMigrateVM,
  usePermissions,
  useVMMigrations,
} from "@/lib/hooks";
import type { VM, VMMigration } from "@/types/api";

const statusLabels: Record<VMMigration["status"], string> = {
  running: "Moving",
  cancelling: "Cancelling",
  completing: "Cleaning up",
  reverting: "Cleaning up",
  succeeded: "Moved",
  failed: "Failed",
  cancelled: "Cancelled",
};

function progress(move: VMMigration): string | null {
  switch (move.status) {
    case "running":
      return move.remainingBytes != null
        ? `${formatMemory(move.remainingBytes)} of memory left to copy`
        : "Preparing the new host";
    case "cancelling":
      return "Waiting for both hosts to stop. The VM may still arrive on the new one.";
    case "completing":
      return "Running on the new host. The old one is cleaning up.";
    case "reverting":
      return "Staying on its host. The other one is cleaning up.";
    default:
      return move.downtimeMs != null ? `Paused for ${move.downtimeMs} ms` : null;
  }
}

/** Live migration (STR-13): moves a running VM to another host of its site. */
export function VMMovesCard({ vm }: { vm: VM }) {
  const isQEMU = vm.hypervisorType === "qemu";
  const { permissions } = usePermissions([
    { key: "migrate", action: "vm:migrate", node: { type: "virtual_machine", id: vm.id } },
  ]);
  const { data: moves = [], error } = useVMMigrations(vm.id, { enabled: isQEMU });
  // Empty for someone who may not list agents; the scheduler still chooses one.
  const { data: agents = [] } = useAgents();
  const migrate = useMigrateVM(vm.id);
  const cancel = useCancelVMMigration(vm.id);
  const invalidateVMs = useInvalidateVMs();
  const [isOpen, setIsOpen] = useState(false);
  const [target, setTarget] = useState("");

  const activeMove = moves.find(isMoveActive);

  const [recovery, setRecovery] = useState("");
  const [confirmation, setConfirmation] = useState("");
  const destination = agents.find((agent) => agent.id === activeMove?.targetAgentId);
  const { permissions: hostPermissions } = usePermissions(
    activeMove
      ? [
          {
            key: "manage",
            action: "agent:manage",
            node: { type: "agent", id: activeMove.targetAgentId },
          },
        ]
      : []
  );
  const canRecover =
    permissions.migrate &&
    hostPermissions.manage &&
    (activeMove?.status === "running" || activeMove?.status === "cancelling") &&
    (!destination || destination.status === "offline");

  // The VM changes hosts without a new generation, so nothing else refetches it.
  const phase = activeMove?.status;
  const previousPhase = useRef(phase);
  useEffect(() => {
    if (previousPhase.current && previousPhase.current !== phase) void invalidateVMs();
    previousPhase.current = phase;
  }, [phase, invalidateVMs]);

  if (!isQEMU || (!permissions.migrate && moves.length === 0)) return null;

  const current = agents.find((agent) => agent.id === vm.hypervisorId);
  const targets = agents.filter(
    (agent) =>
      agent.id !== vm.hypervisorId &&
      agent.status === "online" &&
      (!current || agent.siteId === current.siteId)
  );
  const agentName = (id: string) => agents.find((agent) => agent.id === id)?.name ?? id.slice(0, 8);

  const setOpen = (open: boolean) => {
    setIsOpen(open);
    if (!open) setTarget("");
  };

  const submit = async () => {
    try {
      await migrate.mutateAsync(target || undefined);
      toast.success(`Moving ${vm.name}`);
      setOpen(false);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to move the VM"));
    }
  };

  const cancelMove = async (move: VMMigration, targetIsGone = false) => {
    try {
      await cancel.mutateAsync(
        targetIsGone ? { migrationId: move.id, targetIsGone: true } : move.id
      );
      setRecovery("");
    } catch (error) {
      toast.error(errorMessage(error, "Failed to cancel the move"));
    }
  };

  return (
    <>
      {canRecover && activeMove && recovery === activeMove.id && (
        <FormDialogFrame
          open
          onOpenChange={() => setRecovery("")}
          title="Declare target permanently offline?"
          description={`Only proceed after verifying that ${destination?.name ?? "the target"} is powered off permanently. If it still runs this VM, both hosts can write to the same disks and corrupt them.`}
          destructive
          submitLabel="Recover on source"
          isPending={cancel.isPending}
          disabled={confirmation !== activeMove.targetAgentId}
          onSubmit={() => void cancelMove(activeMove, true)}
        >
          <Field
            id="confirm-target"
            label="Enter the target agent ID to confirm"
            hint={activeMove.targetAgentId}
          >
            <Input
              id="confirm-target"
              value={confirmation}
              onChange={(e) => setConfirmation(e.target.value)}
            />
          </Field>
        </FormDialogFrame>
      )}
      <Card className="bg-card border-border">
        <CardHeader className="flex flex-row items-center justify-between space-y-0">
          <div>
            <CardTitle className="text-lg font-semibold text-foreground">Host moves</CardTitle>
            <p className="mt-1 text-sm text-muted-foreground">
              Move this VM to another host of its site while it runs. Its disks must be in a Ceph
              pool.
            </p>
          </div>
          {permissions.migrate && (
            <Button
              size="sm"
              disabled={vm.status !== "Running" || !!activeMove}
              title={
                activeMove
                  ? "The VM is already being moved"
                  : vm.status !== "Running"
                    ? "The VM must be running to be moved"
                    : undefined
              }
              onClick={() => setOpen(true)}
            >
              <ArrowRightLeft className="h-4 w-4" />
              Move
            </Button>
          )}
        </CardHeader>
        <CardContent>
          {error ? (
            <p className="text-sm text-destructive">Failed to load the VM&apos;s moves.</p>
          ) : moves.length ? (
            <div className="divide-y divide-border">
              {moves.slice(0, 5).map((move) => (
                <div
                  key={move.id}
                  className="flex items-center justify-between gap-4 py-4 first:pt-0 last:pb-0"
                >
                  <div className="min-w-0">
                    <div className="flex flex-wrap items-center gap-2">
                      <p className="font-medium text-foreground">
                        <Link href={`/agents/${move.sourceAgentId}`} className="hover:underline">
                          {agentName(move.sourceAgentId)}
                        </Link>
                        {" to "}
                        <Link href={`/agents/${move.targetAgentId}`} className="hover:underline">
                          {agentName(move.targetAgentId)}
                        </Link>
                      </p>
                      <Badge
                        variant={
                          move.status === "succeeded"
                            ? "default"
                            : move.status === "failed"
                              ? "destructive"
                              : "secondary"
                        }
                      >
                        {isMoveActive(move) && <Loader2 className="animate-spin" />}
                        {statusLabels[move.status]}
                      </Badge>
                    </div>
                    <p className="mt-1 text-xs text-muted-foreground">
                      {[progress(move), move.createdAt && formatDateTime(move.createdAt)]
                        .filter(Boolean)
                        .join(" · ")}
                    </p>
                    {move.error && <p className="mt-1 text-xs text-destructive">{move.error}</p>}
                  </div>
                  {canRecover && move.id === activeMove?.id && (
                    <Button
                      variant="outline"
                      size="sm"
                      disabled={cancel.isPending}
                      onClick={() => {
                        setRecovery(move.id);
                        setConfirmation("");
                      }}
                    >
                      Recover move
                    </Button>
                  )}
                  {move.status === "running" && permissions.migrate && (
                    <Button
                      size="sm"
                      variant="outline"
                      disabled={cancel.isPending}
                      onClick={() => void cancelMove(move)}
                    >
                      Cancel
                    </Button>
                  )}
                </div>
              ))}
            </div>
          ) : (
            <p className="text-sm text-muted-foreground">This VM has not been moved.</p>
          )}
        </CardContent>
      </Card>

      <FormDialogFrame
        open={isOpen}
        onOpenChange={setOpen}
        title="Move this VM"
        description={`“${vm.name}” keeps running and pauses for a moment at the end. You can't change it or its volumes until the move is over.`}
        submitLabel="Move"
        pendingLabel="Starting…"
        isPending={migrate.isPending}
        onSubmit={() => void submit()}
      >
        <Field
          id="vm-move-target"
          label="New host"
          hint="It must be able to run this VM's CPU type."
        >
          <NativeSelect
            id="vm-move-target"
            value={target}
            onChange={(event) => setTarget(event.target.value)}
          >
            <option value="">Choose automatically</option>
            {targets.map((agent) => (
              <option key={agent.id} value={agent.id}>
                {agent.name}
              </option>
            ))}
          </NativeSelect>
        </Field>
      </FormDialogFrame>
    </>
  );
}
