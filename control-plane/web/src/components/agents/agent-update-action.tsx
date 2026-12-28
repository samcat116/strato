"use client";

import { errorMessage } from "@/lib/errors";

import { useState } from "react";
import { ArrowUpCircle, Loader2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { toast } from "sonner";
import { useUpdateAgent } from "@/lib/hooks";
import { ApiError } from "@/lib/api/client";
import type { Agent } from "@/types/api";

interface AgentUpdateActionProps {
  agent: Agent;
  size?: "sm" | "default";
}

/**
 * "Update" button shown when an online agent runs a version older than the
 * deployment's target. Confirms the restart caveats, then assigns the update as
 * desired state (STR-145): the request returns as soon as the assignment is
 * durable, and the agent converges on its next sync — its progress shows on the
 * auto-update card.
 *
 * A 409 is a refusal. One of them — hosted sandboxes, whose runtime does not
 * re-adopt after a restart — the operator may override, so the dialog surfaces
 * the reason and offers a force retry. The others (offline, already at the
 * target, too old a wire protocol) are not waivable, and force would return the
 * identical refusal, so they get the reason without the retry. "Already at the
 * target" is reachable by a race — the agent re-registers between the list
 * render and the click — which is exactly when a dead retry button is most
 * tempting. Matching on prose is the weak part; a machine-readable refusal code
 * on the endpoint would be the real fix.
 */
export function AgentUpdateAction({ agent, size = "default" }: AgentUpdateActionProps) {
  const [open, setOpen] = useState(false);
  const [conflict, setConflict] = useState<string | null>(null);
  const updateAgent = useUpdateAgent();
  // Only the sandbox caveat is waivable; see the note above.
  const forceWaivable = conflict?.includes("sandbox") ?? false;

  if (!agent.updateAvailable || !agent.isOnline) {
    return null;
  }

  const closeDialog = () => {
    setOpen(false);
    setConflict(null);
  };

  const handleUpdate = async (force: boolean) => {
    try {
      const result = await updateAgent.mutateAsync({ id: agent.id, force });
      closeDialog();
      toast.success(
        result.message ?? `Agent is updating to ${result.targetVersion} and restarting`
      );
    } catch (error) {
      if (error instanceof ApiError && error.status === 409) {
        // Refused with a reason the operator may override — offer force.
        setConflict(error.message);
      } else {
        closeDialog();
        toast.error(errorMessage(error, "Failed to update agent"));
      }
    }
  };

  return (
    <>
      <Button
        variant="outline"
        size={size}
        className="border-warning/50 text-warning hover:bg-warning/10"
        onClick={() => setOpen(true)}
      >
        <ArrowUpCircle className="h-4 w-4" />
        Update
      </Button>

      <Dialog open={open} onOpenChange={(next) => (next ? setOpen(true) : closeDialog())}>
        <DialogContent className="bg-card border-border text-foreground">
          <DialogHeader>
            <DialogTitle>
              Update {agent.name}
              {agent.targetVersion ? ` to ${agent.targetVersion}` : ""}?
            </DialogTitle>
            <DialogDescription className="text-muted-foreground" asChild>
              <div className="space-y-2">
                <p>
                  The agent downloads the new version, checks it and restarts.
                  During the restart:
                </p>
                <ul className="list-disc pl-5 space-y-1">
                  <li>The agent disconnects briefly and comes back on its own.</li>
                  <li>
                    VMs keep running.
                  </li>
                  <li>
                    Sandboxes keep running too, but afterwards you can{" "}
                    <span className="font-medium">only delete</span> them.
                  </li>
                </ul>
                <p>
                  If the check fails, the current version stays. After an
                  update, the old one is kept as <code>.prev</code>, so you can
                  roll back by hand.
                </p>
              </div>
            </DialogDescription>
          </DialogHeader>
          {conflict && (
            <p className="text-sm text-warning">
              {conflict}
            </p>
          )}
          {updateAgent.isPending && (
            <p className="text-sm text-muted-foreground">Assigning the update…</p>
          )}
          <DialogFooter>
            <Button
              variant="outline"
              className="border-input"
              onClick={closeDialog}
              disabled={updateAgent.isPending}
            >
              Cancel
            </Button>
            {(conflict === null || forceWaivable) && (
              <Button
                onClick={() => handleUpdate(forceWaivable)}
                disabled={updateAgent.isPending}
              >
                {updateAgent.isPending ? (
                  <Loader2 className="h-4 w-4 animate-spin" />
                ) : (
                  <ArrowUpCircle className="h-4 w-4" />
                )}
                {forceWaivable ? "Force update" : "Update"}
              </Button>
            )}
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}
