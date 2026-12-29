"use client";

import { Loader2, Trash2 } from "lucide-react";
import { toast } from "sonner";

import { OptionPicker } from "@/components/policies/option-picker";
import { useNameOptions } from "@/components/policies/use-policy-options";
import { Button } from "@/components/ui/button";
import { Label } from "@/components/ui/label";
import { Skeleton } from "@/components/ui/skeleton";
import {
  groupErrorMessage,
  useAddGroupMachine,
  useGroupMachines,
  useRemoveGroupMachine,
} from "@/lib/hooks";
import type { Group, GroupMachine } from "@/types/api";

const TYPE_LABELS: Record<GroupMachine["type"], string> = {
  virtual_machine: "VM",
  sandbox: "Sandbox",
  service_account: "Service account",
  workload: "Other workload",
};

/** The VMs, sandboxes and service accounts in a group (#2007). */
export function GroupMachines({
  orgId,
  group,
  canManage,
}: {
  orgId: string;
  group: Group;
  canManage: boolean;
}) {
  const { data: machines = [], isLoading, error } = useGroupMachines(orgId, group.id);
  const remove = useRemoveGroupMachine(orgId, group.id);

  const handleRemove = async (machine: GroupMachine) => {
    try {
      await remove.mutateAsync(machine);
      toast.success(`Removed ${machine.name ?? "the machine"}`);
    } catch (error) {
      toast.error(groupErrorMessage(error, "Failed to remove the machine"));
    }
  };

  return (
    <section className="space-y-2" aria-labelledby="group-machines">
      <Label id="group-machines" className="text-foreground">
        VMs, sandboxes and service accounts
        {machines.length > 0 ? ` (${machines.length})` : ""}
      </Label>
      {canManage && !error && <AddMachine orgId={orgId} group={group} machines={machines} />}
      {error ? (
        <p role="alert" className="text-sm text-destructive">
          Unable to load the machines in this group.
        </p>
      ) : isLoading ? (
        <Skeleton className="h-11 w-full bg-muted" />
      ) : machines.length === 0 ? (
        <p className="text-sm text-muted-foreground py-2 text-center">
          No machines in this group.
        </p>
      ) : (
        <ul className="divide-y divide-border rounded-md border border-border max-h-64 overflow-y-auto">
          {machines.map((machine) => {
            const label = machine.name ?? machine.id;
            const removing = remove.isPending && remove.variables?.id === machine.id;
            return (
              <li key={machine.id} className="flex items-center justify-between px-3 py-2">
                <div className="flex min-w-0 flex-1 flex-col">
                  <span className="truncate text-sm font-medium text-foreground">{label}</span>
                  <span className="truncate text-xs text-muted-foreground">
                    {[TYPE_LABELS[machine.type], machine.project].filter(Boolean).join(" in ")}
                  </span>
                </div>
                {canManage && (
                  <Button
                    size="icon-sm"
                    variant="ghost"
                    className="text-muted-foreground hover:text-destructive hover:bg-destructive/10"
                    onClick={() => handleRemove(machine)}
                    disabled={remove.isPending}
                    aria-label={`Remove ${label}`}
                  >
                    {removing ? (
                      <Loader2 className="h-4 w-4 animate-spin" />
                    ) : (
                      <Trash2 className="h-4 w-4" />
                    )}
                  </Button>
                )}
              </li>
            );
          })}
        </ul>
      )}
    </section>
  );
}

/** Apart from the list, so that only those who may add one load what there is. */
function AddMachine({
  orgId,
  group,
  machines,
}: {
  orgId: string;
  group: Group;
  machines: GroupMachine[];
}) {
  const { principals } = useNameOptions(orgId);
  const add = useAddGroupMachine(orgId, group.id);
  const present = new Set(machines.map(({ type, id }) => `${type}/${id}`));
  const options = principals.filter(
    ({ item, key }) => item.type in TYPE_LABELS && !present.has(key)
  );

  const handlePick = async (key: string) => {
    const option = options.find((option) => option.key === key);
    if (!option) return;
    const { type, id } = option.item;
    try {
      await add.mutateAsync({ type: type as GroupMachine["type"], id });
      toast.success(`Added ${option.label} to ${group.name}`);
    } catch (error) {
      toast.error(groupErrorMessage(error, `Failed to add ${option.label}`));
    }
  };

  return (
    <OptionPicker
      id="add-group-machine"
      label="Add a machine"
      placeholder="Add a VM, sandbox or service account"
      options={options}
      onPick={handlePick}
    />
  );
}
