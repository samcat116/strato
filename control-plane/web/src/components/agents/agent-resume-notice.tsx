"use client";

import { PauseCircle } from "lucide-react";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { errorMessage } from "@/lib/errors";
import { usePermissions, useResumeAgent } from "@/lib/hooks";
import type { Agent } from "@/types/api";

/** Says that an administrator is keeping the agent offline, and undoes it. */
export function AgentResumeNotice({ agent }: { agent: Agent }) {
  const resume = useResumeAgent();
  const { permissions } = usePermissions([
    {
      key: "manage",
      action: "agent:manage",
      node: { type: "agent", id: agent.id },
    },
  ]);

  if (!agent.administrativelyOffline) return null;

  return (
    <div
      role="status"
      className="flex flex-wrap items-center gap-3 rounded-lg border border-warning/30 bg-warning/10 p-4 text-sm"
    >
      <PauseCircle className="size-5 shrink-0 text-warning" />
      <div className="min-w-0 flex-1">
        <p className="font-medium">An administrator took this agent offline</p>
        <p className="text-muted-foreground">
          It can&apos;t reconnect until it is resumed.
        </p>
      </div>
      {permissions.manage && (
        <Button
          size="sm"
          variant="outline"
          disabled={resume.isPending}
          onClick={() =>
            resume.mutate(agent.id, {
              onSuccess: () =>
                toast.success(
                  `${agent.name} can reconnect. It shows as online once it reports in.`
                ),
              onError: (error) =>
                toast.error(errorMessage(error, "Failed to resume agent")),
            })
          }
        >
          Resume Agent
        </Button>
      )}
    </div>
  );
}
