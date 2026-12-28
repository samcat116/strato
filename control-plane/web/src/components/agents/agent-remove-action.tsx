"use client";

import { useState } from "react";
import { useRouter } from "next/navigation";

import { Button } from "@/components/ui/button";
import { usePermissions, useRemoveAgent } from "@/lib/hooks";
import type { Agent } from "@/types/api";
import { RevokeIdentityDialog } from "./revoke-identity-dialog";

export function AgentRemoveAction({ agent }: { agent: Agent }) {
  const router = useRouter();
  const [open, setOpen] = useState(false);
  const removeAgent = useRemoveAgent();
  const { permissions } = usePermissions([
    {
      key: "manage",
      action: "agent:manage",
      node: { type: "agent", id: agent.id },
    },
  ]);

  if (!permissions.manage) return null;

  return (
    <>
      <Button
        variant="outline"
        className="text-destructive hover:bg-destructive/10 hover:text-destructive"
        onClick={() => setOpen(true)}
      >
        Remove Agent
      </Button>
      {open && (
        <RevokeIdentityDialog
          title={`Remove ${agent.name}?`}
          description="This removes the host from Strato and revokes its identity. Move or delete its VMs, sandboxes and volumes first. For a permanently lost host, follow the lost-host procedure in the observability runbook. To bring the host back, enroll it again."
          submitLabel="Remove Agent"
          successMessage={`Agent "${agent.name}" removed`}
          errorFallback="Failed to remove agent"
          onRevoke={async (skipSpireDeprovision) => {
            await removeAgent.mutateAsync({ id: agent.id, skipSpireDeprovision });
            router.push("/agents");
          }}
          onClose={() => setOpen(false)}
        />
      )}
    </>
  );
}
