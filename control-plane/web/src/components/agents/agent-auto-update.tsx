"use client";

import { formatDateTime } from "@/lib/format-time";

import { errorMessage } from "@/lib/errors";

import { Loader2, AlertTriangle, PauseCircle, XCircle } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Badge } from "@/components/ui/badge";
import { toast } from "sonner";
import { useCancelAgentUpdate, usePatchAgent } from "@/lib/hooks";
import type { Agent } from "@/types/api";
import { PageSection } from "./detail-rows";

interface AgentAutoUpdateProps {
  agent: Agent;
}

/**
 * Auto-update enrollment and rollout status (issue #434). Enrolled agents are
 * updated by the control plane, by default one at a time: the fleet rollout
 * assigns the target version, the agent converges when its own preconditions
 * allow (no in-flight work, not containerized), and the next agent follows only
 * once this one re-registers healthy.
 *
 * The in-flight/blocked/failed status below is shown for manually requested
 * updates too — since STR-145 the Update button assigns the same field.
 */
export function AgentAutoUpdate({ agent }: AgentAutoUpdateProps) {
  const patchAgent = usePatchAgent();
  const cancelUpdate = useCancelAgentUpdate();

  const isThere =
    agent.updateDesiredVersion?.replace(/^v/, "") === agent.version.replace(/^v/, "");

  const toggle = async (autoUpdate: boolean) => {
    try {
      await patchAgent.mutateAsync({ id: agent.id, autoUpdate });
      toast.success(
        autoUpdate
          ? `${agent.name} enrolled in auto-update`
          : `${agent.name} withdrawn from auto-update`
      );
    } catch (error) {
      toast.error(errorMessage(error, "Failed to update agent"));
    }
  };

  const cancel = async () => {
    try {
      await cancelUpdate.mutateAsync({ id: agent.id });
      toast.success(`Update assignment for ${agent.name} cancelled`);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to cancel the update"));
    }
  };

  return (
    <PageSection
      title={
        <>
          Auto-update
          {agent.autoUpdate ? (
            <Badge className="bg-success">Enabled</Badge>
          ) : (
            <Badge variant="secondary" className="bg-muted">
              Disabled
            </Badge>
          )}
        </>
      }
      info="Strato updates agents one at a time, or a few at once if your administrator allows it, and stops if one isn't healthy again afterwards. VMs keep running. An agent with operations in progress waits, and one in a container isn't updated. Strato also makes the changes to the host that nobody notices, such as a newer CoreDNS."
      actions={
        <Button
          variant="outline"
          size="sm"
          className="border-input"
          onClick={() => toggle(!agent.autoUpdate)}
          disabled={patchAgent.isPending}
        >
          {patchAgent.isPending && <Loader2 className="h-4 w-4 animate-spin" />}
          {agent.autoUpdate ? "Disable" : "Enable"}
        </Button>
      }
    >
      <div className="space-y-3 border-t border-border pt-3 text-sm">
        {agent.updateDesiredVersion && (
          <div className="flex items-start justify-between gap-2 text-foreground">
            <div className="flex items-start gap-2">
              {agent.updateFailureReason ? (
                <AlertTriangle className="h-4 w-4 mt-0.5 text-destructive" />
              ) : (
                <Loader2 className="h-4 w-4 mt-0.5 animate-spin text-muted-foreground" />
              )}
              <p>
                {/* It keeps the assignment until the new version is known to work
                    and the host has what it expects. */}
                {isThere ? "Checking" : "Updating to"}{" "}
                <span className="font-medium">{agent.updateDesiredVersion}</span>
                {isThere && " and this host's setup"}
                {agent.updateAssignmentSource === "manual" ? " (requested manually)" : ""}
                {agent.updateAttemptedAt
                  ? ` (assigned ${formatDateTime(agent.updateAttemptedAt)})`
                  : " (waiting on the agent)"}
              </p>
            </div>
            {/* The way out of an update that can never land — the agent it was
                assigned to is usually the reason, so re-issuing it is refused
                (offline) and it will never converge on its own. */}
            <Button
              variant="ghost"
              size="sm"
              className="shrink-0 text-muted-foreground"
              onClick={cancel}
              disabled={cancelUpdate.isPending}
            >
              {cancelUpdate.isPending ? (
                <Loader2 className="h-4 w-4 animate-spin" />
              ) : (
                <XCircle className="h-4 w-4" />
              )}
              Cancel
            </Button>
          </div>
        )}

        {agent.updateBlockedReason && (
          <div className="flex items-start gap-2 text-warning">
            <PauseCircle className="h-4 w-4 mt-0.5" />
            <p>Blocked: {agent.updateBlockedReason}</p>
          </div>
        )}

        {agent.updateFailureReason && (
          <div className="flex items-start gap-2 text-destructive">
            <AlertTriangle className="h-4 w-4 mt-0.5" />
            <p>
              Update failed{agent.updateAssignmentSource === "manual" ? "" : " (rollout halted here)"}:{" "}
              {agent.updateFailureReason}.{" "}
              {isThere
                ? `Once that is fixed, cancel this${agent.autoUpdate ? ", and Strato tries again" : ""}.`
                : "Once the agent is online, retry with Update. Or cancel the update, or turn auto-update on again."}
            </p>
          </div>
        )}
      </div>
    </PageSection>
  );
}
