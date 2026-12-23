"use client";

import { useState } from "react";
import { Pencil, Trash2 } from "lucide-react";
import { toast } from "sonner";

import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import {
  floatingIPsApi,
  type FloatingIPPool,
} from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import { usePermissions } from "@/lib/hooks";
import { useAuth } from "@/providers";
import { confirmAction } from "@/providers/confirmation-provider";
import type { ActionCheckItem, Site } from "@/types/api";

/** A pool has no IAM node of its own: managing its owner is managing it. */
function manageCheck(pool: FloatingIPPool): ActionCheckItem[] {
  if (pool.organizationId) {
    return [
      {
        key: pool.id,
        action: "org:update",
        node: { type: "organization", id: pool.organizationId },
      },
    ];
  }
  if (pool.organizationalUnitId) {
    return [
      {
        key: pool.id,
        action: "folder:update",
        node: { type: "organizational_unit", id: pool.organizationalUnitId },
      },
    ];
  }
  return [];
}

interface FloatingIPPoolTableProps {
  pools: FloatingIPPool[];
  sites: Site[];
  isLoading: boolean;
  onEdit: (pool: FloatingIPPool) => void;
  onDeleted: () => void;
}

export function FloatingIPPoolTable({
  pools,
  sites,
  isLoading,
  onEdit,
  onDeleted,
}: FloatingIPPoolTableProps) {
  const [busyId, setBusyId] = useState<string | null>(null);
  const { user } = useAuth();
  const { permissions } = usePermissions(pools.flatMap(manageCheck));
  // Pools from before pools had owners have nothing to check against. The API
  // lets only system administrators manage those.
  const canManage = (pool: FloatingIPPool) =>
    pool.organizationId || pool.organizationalUnitId
      ? permissions[pool.id]
      : user?.isSystemAdmin;

  const remove = async (pool: FloatingIPPool) => {
    const confirmed = await confirmAction({
      title: "Delete address pool",
      description: `Delete "${pool.name}" (${pool.cidr})? No more addresses can be allocated from it.`,
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    setBusyId(pool.id);
    try {
      await floatingIPsApi.deletePool(pool.id);
      toast.success(`Address pool "${pool.name}" deleted`);
      onDeleted();
    } catch (error) {
      toast.error(errorMessage(error, "Failed to delete address pool"));
    } finally {
      setBusyId(null);
    }
  };

  return (
    <ResourceTable
      columns={["Name", "CIDR", "Gateway", "Site", "Allocated"]}
      isLoading={isLoading}
      isEmpty={pools.length === 0}
      emptyMessage="No address pools found. Create one before allocating floating IPs."
    >
      {pools.map((pool) => (
        <TableRow key={pool.id}>
          <TableCell className="font-medium">{pool.name}</TableCell>
          <TableCell className="font-mono text-foreground/80">
            {pool.cidr}
          </TableCell>
          <TableCell className="font-mono text-foreground/80">
            {pool.gateway ?? "—"}
          </TableCell>
          <TableCell className="text-foreground/80">
            {sites.find((site) => site.id === pool.siteId)?.name ?? pool.siteId}
          </TableCell>
          <TableCell className="text-foreground/80">
            {pool.allocatedCount}
          </TableCell>
          <TableCell className="text-right">
            {canManage(pool) && (
              <>
                <RowAction
                  icon={Pencil}
                  label={`Edit ${pool.name}`}
                  title="Edit address pool"
                  onClick={() => onEdit(pool)}
                />
                <RowAction
                  icon={Trash2}
                  destructive
                  label={`Delete ${pool.name}`}
                  title={
                    pool.allocatedCount > 0
                      ? "Release its addresses before deleting"
                      : "Delete address pool"
                  }
                  disabled={pool.allocatedCount > 0}
                  busy={busyId === pool.id}
                  onClick={() => void remove(pool)}
                />
              </>
            )}
          </TableCell>
        </TableRow>
      ))}
    </ResourceTable>
  );
}
