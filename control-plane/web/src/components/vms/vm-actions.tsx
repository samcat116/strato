"use client";

import { WorkloadActions } from "@/components/workloads/workload-actions";
import { vmsApi } from "@/lib/api/vms";
import type { VM } from "@/types/api";

type VMAction = "start" | "stop" | "restart" | "pause" | "resume" | "delete";

interface VMActionsProps {
  vm: VM;
  onActionComplete?: () => void;
  allowedActions?: Partial<Record<VMAction, boolean>>;
}

export function VMActions({ vm, ...props }: VMActionsProps) {
  // An unconfirmed VM can be started from Error, but cannot be stopped.
  const canStart = vm.status === "Shutdown" || vm.status === "Created" || vm.status === "Error";
  const running = vm.status === "Running";
  const paused = vm.status === "Paused";

  return (
    <WorkloadActions
      {...props}
      workload={vm}
      resourceKind="virtual_machine"
      api={vmsApi}
      deleteDescription="This permanently deletes the VM and its disk, and can't be undone."
      menu={[
        { action: "start", visible: canStart },
        { action: "stop", visible: running || paused },
        { action: "restart", disabled: !running },
        { action: "pause", visible: running },
        { action: "resume", visible: paused },
      ]}
    />
  );
}
