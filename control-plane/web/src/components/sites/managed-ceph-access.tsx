"use client";

import type { ReactNode } from "react";
import { CheckCircle2, Loader2, Trash2 } from "lucide-react";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { DialogFooter } from "@/components/ui/dialog";
import {
  useCephProjectAccess,
  useDeleteCephProjectAccess,
  useGrantManagedCephAccess,
} from "@/lib/hooks";
import { errorMessage } from "@/lib/errors";
import { confirmAction } from "@/providers/confirmation-provider";

/** Which projects may keep volumes in a cluster that Strato runs. */
export function ManagedCephAccessPanel({
  siteId,
  project,
  hasPool,
  replicaCount,
  picker,
  onClose,
}: {
  siteId: string;
  project: { id: string; name: string } | undefined;
  /** Whether the cluster can hold volumes. */
  hasPool: boolean;
  /** How many copies it keeps, each on another host. */
  replicaCount: number;
  /** Chooses the project, or says why there is none to choose. */
  picker: ReactNode;
  onClose: () => void;
}) {
  const accessQuery = useCephProjectAccess(siteId, project?.id);
  const grant = useGrantManagedCephAccess(siteId, project?.id ?? "");
  const revoke = useDeleteCephProjectAccess(siteId, project?.id ?? "");
  const access = accessQuery.data;
  const isPending = grant.isPending || revoke.isPending;

  const handleGrant = () =>
    grant.mutate(undefined, {
      onError: (error) => toast.error(errorMessage(error, "Failed to give the project access")),
    });

  const handleRevoke = async () => {
    if (
      !(await confirmAction({
        title: "Take access away",
        description: `${project?.name} can then keep no volumes in this cluster. Its volumes there must be deleted first.`,
        confirmLabel: "Remove Access",
      }))
    ) {
      return;
    }
    revoke.mutate(false, {
      onSuccess: () => toast.success("Access removed"),
      onError: (error) => toast.error(errorMessage(error, "Failed to remove the access")),
    });
  };

  return (
    <div className="flex min-h-0 flex-1 flex-col gap-4">
      <div className="-mx-6 min-h-0 flex-1 space-y-4 overflow-y-auto px-6 py-1">
        <p className="text-sm text-muted-foreground">
          A project with access gets a storage pool in this cluster. Strato makes its Ceph identity,
          which can reach nothing but the project&apos;s own volumes.
        </p>
        {picker}
        {!project ? null : accessQuery.isLoading ? (
          <div className="flex items-center gap-2 text-sm text-muted-foreground">
            <Loader2 className="h-4 w-4 animate-spin" />
            Loading project access…
          </div>
        ) : accessQuery.error ? (
          <div className="rounded-md border border-destructive/30 bg-destructive/5 p-3 text-sm text-destructive">
            {errorMessage(accessQuery.error, "Failed to load project access")}
          </div>
        ) : access ? (
          <div className="flex items-start gap-3 rounded-md border p-3 text-sm">
            {access.isReady ? (
              <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-success" />
            ) : (
              <Loader2 className="mt-0.5 h-4 w-4 shrink-0 animate-spin text-muted-foreground" />
            )}
            <div className="min-w-0">
              <div className="font-medium">{access.storagePool.name}</div>
              <div className="text-xs text-muted-foreground">
                {access.isReady
                  ? "The project can keep volumes in this storage pool."
                  : "The storage controller is telling the cluster about the project."}
              </div>
            </div>
          </div>
        ) : (
          <div className="rounded-md border border-dashed p-3 text-sm text-muted-foreground">
            {hasPool
              ? `${project.name} has no access yet.`
              : `Projects can get access once ${replicaCount === 1 ? "a host has" : "three hosts have"} a disk in the cluster.`}
          </div>
        )}
      </div>
      <DialogFooter>
        {access && (
          <Button
            type="button"
            variant="ghost"
            className="text-destructive hover:text-destructive sm:mr-auto"
            onClick={handleRevoke}
            disabled={isPending}
          >
            <Trash2 className="h-4 w-4" />
            Remove Access
          </Button>
        )}
        <Button type="button" variant="outline" onClick={onClose}>
          Close
        </Button>
        {access === null && (
          <Button type="button" onClick={handleGrant} disabled={isPending || !project || !hasPool}>
            Give Access
          </Button>
        )}
      </DialogFooter>
    </div>
  );
}
