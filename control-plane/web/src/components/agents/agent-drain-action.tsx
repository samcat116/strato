"use client";

import { useState } from "react";
import { Loader2 } from "lucide-react";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { InfoTip } from "@/components/ui/info-tip";
import { errorMessage } from "@/lib/errors";
import {
  useAgentDrain,
  useCordonAgent,
  useDrainAgent,
  usePermissions,
} from "@/lib/hooks";
import type { Agent } from "@/types/api";
import {
  countWorkloads,
  DrainWorkloadList,
  workloadsBy,
} from "./drain-workloads";

/** Takes a host out of use, after showing what has to stay on it. */
export function AgentDrainAction({ agent }: { agent: Agent }) {
  const [open, setOpen] = useState(false);
  const { permissions } = usePermissions([
    {
      key: "manage",
      action: "agent:manage",
      node: { type: "agent", id: agent.id },
    },
  ]);

  // The notice on the page has what can be done with a host that is.
  if (!permissions.manage || agent.cordoned) return null;

  return (
    <>
      <Button variant="outline" onClick={() => setOpen(true)}>
        Empty Host
      </Button>
      <Dialog open={open} onOpenChange={setOpen}>
        {open && <DrainDialog agent={agent} onClose={() => setOpen(false)} />}
      </Dialog>
    </>
  );
}

function DrainDialog({ agent, onClose }: { agent: Agent; onClose: () => void }) {
  const { data: plan, error } = useAgentDrain(agent.id, true);
  const drain = useDrainAgent();
  const cordon = useCordonAgent();
  const isPending = drain.isPending || cordon.isPending;

  const moves = workloadsBy(plan?.workloads ?? [], "moves");
  const moving = workloadsBy(plan?.workloads ?? [], "moving");
  const waits = workloadsBy(plan?.workloads ?? [], "waits");
  const stays = workloadsBy(plan?.workloads ?? [], "stays");
  const leaving = [...moves, ...moving];
  const canEmpty = leaving.length + waits.length > 0;

  const stopNewWork = () =>
    cordon.mutate(
      { id: agent.id, cordoned: true },
      {
        onSuccess: () => {
          onClose();
          toast.success(`${agent.name} takes no new work`);
        },
        onError: (failure) =>
          toast.error(errorMessage(failure, "Failed to stop new work")),
      }
    );
  const empty = () =>
    drain.mutate(agent.id, {
      onSuccess: () => {
        onClose();
        toast.success(`Emptying ${agent.name}`);
      },
      onError: (failure) =>
        toast.error(errorMessage(failure, "Failed to empty the host")),
    });

  return (
    <DialogContent>
      <DialogHeader>
        <DialogTitle className="flex items-center gap-1.5">
          Empty {agent.name}?
          <InfoTip label="emptying a host">
            For work that interrupts VMs, such as a reboot. The host gets no new
            VMs or sandboxes until you let it take new work again. VMs move while
            they run, two at a time. VMs that moved away don&apos;t come back by
            themselves.
          </InfoTip>
        </DialogTitle>
        <DialogDescription>
          {plan
            ? leaving.length > 0
              ? `${countWorkloads(leaving)} will move to other hosts without stopping.`
              : waits.length > 0
                ? "No VM can leave this host right now."
                : "No running VM on this host can move."
            : error
              ? errorMessage(error, "Couldn't check what runs on this host.")
              : "Checking what runs on this host…"}
        </DialogDescription>
      </DialogHeader>

      {!plan && !error && <Loader2 className="size-5 animate-spin text-muted-foreground" />}
      {plan && waits.length > 0 && (
        <div className="space-y-2">
          <p className="text-sm font-medium">
            {countWorkloads(waits)} can&apos;t move right now. Emptying keeps
            trying for 10 minutes:
          </p>
          <DrainWorkloadList workloads={waits} label="Workloads that wait" />
        </div>
      )}
      {plan && stays.length > 0 && (
        <div className="space-y-2">
          <p className="text-sm font-medium text-warning">
            {countWorkloads(stays)} will stay, and work on the host will interrupt{" "}
            {stays.length === 1 ? "it" : "them"}:
          </p>
          <DrainWorkloadList workloads={stays} label="Workloads that stay" />
        </div>
      )}

      <DialogFooter>
        <Button variant="outline" onClick={onClose}>
          Cancel
        </Button>
        <Button
          variant={plan && !canEmpty ? "default" : "outline"}
          disabled={isPending}
          onClick={stopNewWork}
        >
          Only Stop New Work
        </Button>
        {canEmpty && (
          <Button disabled={isPending} onClick={empty}>
            {drain.isPending && <Loader2 className="size-4 animate-spin" />}
            Empty Host
          </Button>
        )}
      </DialogFooter>
    </DialogContent>
  );
}
