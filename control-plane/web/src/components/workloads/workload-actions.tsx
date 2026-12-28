"use client";

import { useState } from "react";
import { Loader2, MoreHorizontal, Pause, Play, RotateCcw, Square, Trash2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { useAcceptedMutation } from "@/lib/hooks/use-accepted-mutation";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { usePendingMutation } from "@/lib/stores/mutations-store";
import type { AcceptedMutation, OperationKind } from "@/types/api";

const actions = {
  start: { kind: "boot", label: "Start", progress: "Starting", icon: Play, color: "text-success" },
  stop: { kind: "shutdown", label: "Stop", progress: "Stopping", icon: Square, color: "text-destructive" },
  restart: { kind: "reboot", label: "Restart", progress: "Restarting", icon: RotateCcw, color: "text-info" },
  pause: { kind: "pause", label: "Pause", progress: "Pausing", icon: Pause, color: "text-warning" },
  resume: { kind: "resume", label: "Resume", progress: "Resuming", icon: Play, color: "text-success" },
  delete: { kind: "delete", label: "Delete", progress: "Deleting", icon: Trash2, color: "" },
} as const;

type Action = keyof typeof actions;
type LifecycleAction = Exclude<Action, "delete">;
type Mutation = (id: string, key: string) => Promise<AcceptedMutation<{ id: string }>>;

interface WorkloadActionsProps<A extends LifecycleAction> {
  workload: { id: string; name: string };
  resourceKind: "virtual_machine" | "sandbox";
  api: Record<A | "delete", Mutation>;
  menu: { action: A; visible?: boolean; disabled?: boolean }[];
  deleteDescription: string;
  allowedActions?: Partial<Record<Action, boolean>>;
  onActionComplete?: () => void;
}

export function WorkloadActions<A extends LifecycleAction>({
  workload: { id, name },
  resourceKind,
  api,
  menu,
  deleteDescription,
  allowedActions,
  onActionComplete,
}: WorkloadActionsProps<A>) {
  const isVM = resourceKind === "virtual_machine";
  const [showDeleteConfirm, setShowDeleteConfirm] = useState(false);
  const { isLoading: isSubmitting, busyKey, run } = useAcceptedMutation();
  const pending = usePendingMutation(id);
  const { permissions: queriedPermissions } = usePermissions(
    allowedActions ? [] : [...menu.map(({ action }) => action), "delete"].map((action) => ({
      key: action,
      action: `${isVM ? "vm" : "sandbox"}:${action}`,
      node: { type: resourceKind, id },
    }))
  );
  const permissions = allowedActions ?? queriedPermissions;
  const visibleMenu = menu.filter(({ action, visible }) => visible !== false && permissions[action]);

  // A mutation started on another page also locks the menu until convergence.
  const isLoading = isSubmitting || !!pending;
  const isActive = (action: Action) =>
    busyKey ? busyKey === action : pending?.kind === actions[action].kind;

  function handleAction(action: A | "delete") {
    const path = `/api/${isVM ? "vms" : "sandboxes"}/${id}`;
    const kind: OperationKind = actions[action].kind;
    return run({
      busyKey: action,
      intentKey: JSON.stringify(action === "delete"
        ? ["DELETE", path, null]
        : ["POST", `${path}/${action}`, null]),
      request: (key) => api[action](id, key),
      watch: { kind, resourceKind, resourceName: name },
      errorMessage: `Failed to ${action} ${isVM ? "VM" : "sandbox"}`,
      successMessage: `${actions[action].progress} ${name}`,
      onSuccess: () => {
        if (action === "delete") setShowDeleteConfirm(false);
        onActionComplete?.();
      },
    });
  }

  return (
    <div className="flex items-center space-x-2">
      {visibleMenu.map(({ action, disabled }) => {
        if (action !== "start" && action !== "stop") return null;
        const { label, icon: Icon } = actions[action];
        return (
          <Button
            key={action}
            size="sm"
            variant="ghost"
            className={action === "start"
              ? "text-success hover:text-success hover:bg-success/10"
              : "text-destructive hover:text-destructive hover:bg-destructive/10"}
            onClick={() => handleAction(action)}
            disabled={isLoading || disabled}
            aria-label={`${label} ${name}`}
          >
            {isActive(action) ? <Loader2 className="h-4 w-4 animate-spin" /> : <Icon className="h-4 w-4" />}
          </Button>
        );
      })}

      <DropdownMenu>
        <DropdownMenuTrigger asChild>
          <Button
            size="sm"
            variant="ghost"
            className="text-muted-foreground hover:text-foreground"
            disabled={isLoading}
            aria-label={`More actions for ${name}`}
          >
            <MoreHorizontal className="h-4 w-4" />
          </Button>
        </DropdownMenuTrigger>
        <DropdownMenuContent className="bg-card border-border">
          {visibleMenu.map(({ action, disabled }) => {
            const { label, icon: Icon, color } = actions[action];
            return (
              <DropdownMenuItem
                key={action}
                onClick={() => handleAction(action)}
                className="text-foreground hover:bg-accent cursor-pointer"
                disabled={isLoading || disabled}
              >
                <Icon className={`h-4 w-4 ${color}`} />
                {label}
              </DropdownMenuItem>
            );
          })}
          {permissions.delete && (
            <>
              <DropdownMenuSeparator className="bg-muted" />
              <DropdownMenuItem
                onClick={() => setShowDeleteConfirm(true)}
                disabled={isLoading}
                className="text-destructive hover:bg-destructive/10 cursor-pointer"
              >
                <Trash2 className="h-4 w-4" />
                Delete
              </DropdownMenuItem>
            </>
          )}
        </DropdownMenuContent>
      </DropdownMenu>

      <Dialog open={showDeleteConfirm} onOpenChange={setShowDeleteConfirm}>
        <DialogContent className="bg-card border-border text-foreground">
          <DialogHeader>
            <DialogTitle>Delete {name}?</DialogTitle>
            <DialogDescription className="text-muted-foreground">
              {deleteDescription}
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button variant="outline" onClick={() => setShowDeleteConfirm(false)} disabled={isLoading}>
              Cancel
            </Button>
            <Button variant="destructive" onClick={() => handleAction("delete")} disabled={isLoading}>
              {isActive("delete") ? (
                <Loader2 className="h-4 w-4 animate-spin" />
              ) : (
                <Trash2 className="h-4 w-4" />
              )}
              Delete
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </div>
  );
}
