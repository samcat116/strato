"use client";

import { useState } from "react";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { CopyableCode } from "@/components/ui/copyable-code";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { errorMessage } from "@/lib/errors";
import { formatDateTime } from "@/lib/format-time";
import { usePermissions, useRenewAgentCredentials } from "@/lib/hooks";
import type { Agent } from "@/types/api";

/**
 * Gets an offline node back when its SPIRE identity expired while it was off.
 * It can't renew that itself, so an operator runs a command on the host.
 */
export function AgentRenewCredentialsAction({ agent }: { agent: Agent }) {
  const [open, setOpen] = useState(false);
  const renew = useRenewAgentCredentials();
  const { permissions } = usePermissions([
    {
      key: "renew",
      action: "agent:renewCredentials",
      node: { type: "agent", id: agent.id },
    },
  ]);

  // Stay mounted while the dialog is open: the agent comes online as soon as
  // the command works, and the dialog shouldn't vanish under the reader.
  if (!permissions.renew || (agent.isOnline && !open)) return null;

  const onOpenChange = (next: boolean) => {
    setOpen(next);
    // The command holds a credential, so don't keep it for the next opening.
    if (!next) renew.reset();
  };

  return (
    <>
      <Button variant="outline" onClick={() => setOpen(true)}>
        Renew Credentials
      </Button>
      <Dialog open={open} onOpenChange={onOpenChange}>
        <DialogContent className="sm:max-w-2xl">
          <DialogHeader>
            <DialogTitle info="Use this when the host is running but can't reconnect, usually because it was off for more than an hour. The agent and everything placed on it are kept.">
              Renew credentials for {agent.name}
            </DialogTitle>
            {renew.data && (
              <DialogDescription>
                Run this command on the host. The agent reconnects when it
                finishes.
              </DialogDescription>
            )}
          </DialogHeader>
          {renew.data && (
            <CopyableCode
              label={`On ${agent.name}:`}
              value={renew.data.bootstrapCommand}
              copyLabel="Copy renewal command"
              toastMessage="Renewal command copied to clipboard"
              wrap
              hint={`Shown once. It works once, until ${formatDateTime(renew.data.expiresAt)}.`}
            />
          )}
          <DialogFooter>
            {renew.data ? (
              <Button onClick={() => onOpenChange(false)}>Done</Button>
            ) : (
              <>
                <Button variant="outline" onClick={() => onOpenChange(false)}>
                  Cancel
                </Button>
                <Button
                  disabled={renew.isPending}
                  onClick={() =>
                    renew.mutate(agent.id, {
                      onError: (error) =>
                        toast.error(
                          errorMessage(error, "Failed to renew credentials")
                        ),
                    })
                  }
                >
                  Get Command
                </Button>
              </>
            )}
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </>
  );
}
