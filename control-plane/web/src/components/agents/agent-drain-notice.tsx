"use client";

import { DoorClosed } from "lucide-react";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { errorMessage } from "@/lib/errors";
import {
  useAgentDrain,
  useCordonAgent,
  useDrainAgent,
  usePermissions,
  useStopAgentDrain,
} from "@/lib/hooks";
import type { Agent, AgentDrain } from "@/types/api";
import {
  countWorkloads,
  DrainWorkloadList,
  workloadsBy,
} from "./drain-workloads";

function progress(drain: AgentDrain | undefined): { title: string; text?: string } {
  const workloads = drain?.workloads ?? [];
  const moves = workloadsBy(workloads, "moves");
  const moving = workloadsBy(workloads, "moving");
  const moved = workloadsBy(workloads, "moved");
  const stays = workloadsBy(workloads, "stays");
  const waits = workloadsBy(workloads, "waits");
  const remaining = moves.length + moving.length + waits.length;

  switch (drain?.status) {
    case "running":
      return {
        title: "This host is being emptied",
        text: `${moved.length} of ${moved.length + remaining} VMs have moved, ${moving.length} moving now.`,
      };
    case "stopped":
      return {
        title: "Emptying this host was stopped",
        text:
          moving.length > 0
            ? `${countWorkloads(moving)} still finishing a move that had started.`
            : remaining > 0
              ? `${countWorkloads([...moves, ...waits])} can still move.`
              : undefined,
      };
    case "finished":
      return remaining + stays.length === 0
        ? {
            title: "This host is empty",
            text: "Nothing runs here that work on the host could interrupt.",
          }
        : {
            title: "Everything that could move has left this host",
            text:
              moves.length > 0
                ? `${countWorkloads(moves)} could move now. Empty the host again to try.`
                : undefined,
          };
    default:
      return {
        title: "This host takes no new work",
        text: "What already runs here goes on.",
      };
  }
}

/** Says that a host is out of use, how far emptying it has got, and undoes it. */
export function AgentDrainNotice({ agent }: { agent: Agent }) {
  const { permissions } = usePermissions([
    {
      key: "manage",
      action: "agent:manage",
      node: { type: "agent", id: agent.id },
    },
  ]);
  const manage = Boolean(permissions.manage);
  const { data } = useAgentDrain(agent.id, manage && Boolean(agent.cordoned));
  const cordon = useCordonAgent();
  const start = useDrainAgent();
  const stop = useStopAgentDrain();

  if (!agent.cordoned) return null;

  const { title, text } = progress(data);
  const isRunning = data?.status === "running";
  const moves = workloadsBy(data?.workloads ?? [], "moves");
  const waits = workloadsBy(data?.workloads ?? [], "waits");
  const explained = [...waits, ...moves.filter(({ reason }) => reason)];
  const stays = workloadsBy(data?.workloads ?? [], "stays");
  const canEmpty = !isRunning && moves.length + waits.length > 0;
  const isPending = cordon.isPending || start.isPending || stop.isPending;

  return (
    <section
      aria-label="Host out of use"
      className="space-y-4 rounded-lg border border-warning/30 bg-warning/10 p-4 text-sm"
    >
      <div className="flex flex-wrap items-center gap-3">
        <DoorClosed className="size-5 shrink-0 text-warning" />
        <div role="status" className="min-w-0 flex-1">
          <p className="font-medium">{title}</p>
          {text && <p className="text-muted-foreground">{text}</p>}
        </div>
        {manage && (
          <div className="flex flex-wrap gap-2">
            {isRunning && (
              <Button
                size="sm"
                variant="outline"
                disabled={isPending}
                onClick={() =>
                  stop.mutate(agent.id, {
                    onError: (error) =>
                      toast.error(errorMessage(error, "Failed to stop")),
                  })
                }
              >
                Stop Emptying
              </Button>
            )}
            {canEmpty && (
              <Button
                size="sm"
                variant="outline"
                disabled={isPending}
                onClick={() =>
                  start.mutate(agent.id, {
                    onError: (error) =>
                      toast.error(errorMessage(error, "Failed to empty the host")),
                  })
                }
              >
                Empty Host
              </Button>
            )}
            <Button
              size="sm"
              variant="outline"
              disabled={isPending}
              onClick={() =>
                cordon.mutate(
                  { id: agent.id, cordoned: false },
                  {
                    onSuccess: () =>
                      toast.success(`${agent.name} takes new work again`),
                    onError: (error) =>
                      toast.error(
                        errorMessage(error, "Failed to put the host back to work")
                      ),
                  }
                )
              }
            >
              Take New Work Again
            </Button>
          </div>
        )}
      </div>

      {stays.length > 0 && (
        <div className="space-y-2">
          <p className="font-medium">
            {countWorkloads(stays)} can&apos;t move. Work on the host will interrupt{" "}
            {stays.length === 1 ? "it" : "them"}:
          </p>
          <DrainWorkloadList workloads={stays} label="Workloads that stay" />
        </div>
      )}
      {explained.length > 0 && (
        <div className="space-y-2">
          <p className="font-medium">
            {isRunning ? "Waiting to move:" : "Not moved yet:"}
          </p>
          <DrainWorkloadList workloads={explained} label="Workloads that wait" />
        </div>
      )}
    </section>
  );
}
