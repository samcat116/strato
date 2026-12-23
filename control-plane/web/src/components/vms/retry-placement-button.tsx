"use client";

import { Loader2, RotateCw } from "lucide-react";

import { Button } from "@/components/ui/button";
import { vmsApi } from "@/lib/api/vms";
import { usePermissions } from "@/lib/hooks";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { usePendingMutation } from "@/lib/stores/mutations-store";
import type { VM } from "@/types/api";

/**
 * Tries again to find an agent for a VM whose creation failed before one took
 * it. Renders nothing for a VM the control plane would refuse.
 */
export function RetryPlacementButton({ vm }: { vm: VM }) {
  const { isLoading, run } = useAcceptedMutation();
  const pendingMutation = usePendingMutation(vm.id);
  const { permissions } = usePermissions([
    {
      key: "start",
      action: "vm:start",
      node: { type: "virtual_machine", id: vm.id },
    },
  ]);

  if (vm.status !== "Error" || vm.hypervisorId || !permissions.start) {
    return null;
  }
  const isBusy = isLoading || !!pendingMutation;

  return (
    <Button
      size="sm"
      variant="outline"
      disabled={isBusy}
      onClick={() =>
        void run({
          intentKey: JSON.stringify([
            "POST",
            `/api/vms/${vm.id}/retry-placement`,
            null,
          ]),
          request: (idempotencyKey) =>
            vmsApi.retryPlacement(vm.id, idempotencyKey),
          watch: {
            kind: "create",
            resourceKind: "virtual_machine",
            resourceName: vm.name,
          },
          errorMessage: "Failed to retry placement",
          successMessage: `Looking for an agent for ${vm.name}`,
        })
      }
    >
      {isBusy ? <Loader2 className="animate-spin" /> : <RotateCw />}
      Retry Placement
    </Button>
  );
}
