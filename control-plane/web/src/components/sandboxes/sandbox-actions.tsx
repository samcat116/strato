"use client";

import { WorkloadActions } from "@/components/workloads/workload-actions";
import { sandboxesApi } from "@/lib/api/sandboxes";
import type { Sandbox } from "@/types/api";

type SandboxAction = "start" | "stop" | "restart" | "delete";

interface SandboxActionsProps {
  sandbox: Sandbox;
  onActionComplete?: () => void;
  allowedActions?: Partial<Record<SandboxAction, boolean>>;
}

export function SandboxActions({ sandbox, ...props }: SandboxActionsProps) {
  const canStart =
    sandbox.status === "Stopped" ||
    sandbox.status === "Suspended" ||
    sandbox.status === "Exited" ||
    sandbox.status === "Error";
  // An unconfirmed sandbox can still be running, so allow Stop from Error (STR-194).
  const canStop = sandbox.status === "Running" || sandbox.status === "Error";

  return (
    <WorkloadActions
      {...props}
      workload={sandbox}
      resourceKind="sandbox"
      api={sandboxesApi}
      deleteDescription="This permanently deletes the sandbox and can't be undone."
      menu={[
        { action: "start", visible: canStart },
        { action: "stop", visible: canStop },
        { action: "restart", disabled: sandbox.status !== "Running" },
      ]}
    />
  );
}
