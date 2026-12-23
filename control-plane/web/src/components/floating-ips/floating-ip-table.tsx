"use client";

import { useState } from "react";
import Link from "next/link";
import { Link2, Trash2, Unlink } from "lucide-react";
import { toast } from "sonner";

import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import {
  floatingIPsApi,
  type FloatingIP,
  type FloatingIPPool,
} from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import { usePermissions } from "@/lib/hooks";
import { confirmAction } from "@/providers/confirmation-provider";
import type { VM } from "@/types/api";

interface FloatingIPTableProps {
  floatingIPs: FloatingIP[];
  pools: FloatingIPPool[];
  vms: VM[];
  isLoading: boolean;
  onAttach: (address: FloatingIP) => void;
  onChanged: () => void;
}

export function FloatingIPTable({
  floatingIPs,
  pools,
  vms,
  isLoading,
  onAttach,
  onChanged,
}: FloatingIPTableProps) {
  const [busyId, setBusyId] = useState<string | null>(null);
  const { permissions } = usePermissions(
    floatingIPs.flatMap((address) =>
      (["attach", "detach", "release"] as const).map((verb) => ({
        key: `${verb}:${address.id}`,
        action: `floatingip:${verb}`,
        node: { type: "floating_ip" as const, id: address.id },
      }))
    )
  );

  const run = async (
    address: FloatingIP,
    work: () => Promise<unknown>,
    success: string,
    failure: string
  ) => {
    setBusyId(address.id);
    try {
      await work();
      toast.success(success);
      onChanged();
    } catch (error) {
      toast.error(errorMessage(error, failure));
    } finally {
      setBusyId(null);
    }
  };

  const detach = async (address: FloatingIP, vmName: string) => {
    const confirmed = await confirmAction({
      title: "Detach floating IP",
      description: `Detach ${address.address} from ${vmName}? Connections through this address are dropped.`,
      confirmLabel: "Detach",
    });
    if (!confirmed) return;
    await run(
      address,
      () => floatingIPsApi.detach(address.id),
      `${address.address} detached`,
      "Failed to detach floating IP"
    );
  };

  const release = async (address: FloatingIP) => {
    const confirmed = await confirmAction({
      title: "Release floating IP",
      description: `Release ${address.address} back to its pool? Another project may be given it.`,
      confirmLabel: "Release",
    });
    if (!confirmed) return;
    await run(
      address,
      () => floatingIPsApi.release(address.id),
      `${address.address} released`,
      "Failed to release floating IP"
    );
  };

  return (
    <ResourceTable
      columns={["Address", "Attached To", "Network", "Pool"]}
      isLoading={isLoading}
      isEmpty={floatingIPs.length === 0}
      emptyMessage="No floating IPs found. Allocate one to get started."
    >
      {floatingIPs.map((address) => {
        const vmName =
          vms.find((vm) => vm.id === address.vmId)?.name ?? address.vmId;
        const busy = busyId === address.id;
        return (
          <TableRow key={address.id}>
            <TableCell className="font-mono font-medium">
              {address.address}
            </TableCell>
            <TableCell>
              {address.vmId ? (
                <>
                  <Link
                    href={`/vms/${address.vmId}`}
                    className="text-info hover:underline"
                  >
                    {vmName}
                  </Link>
                  {address.fixedIP && (
                    <span className="ml-2 font-mono text-xs text-muted-foreground">
                      {address.fixedIP}
                    </span>
                  )}
                </>
              ) : (
                <span className="text-muted-foreground">Not attached</span>
              )}
            </TableCell>
            <TableCell className="text-foreground/80">
              {address.networkName ?? address.networkId ?? "—"}
            </TableCell>
            <TableCell className="text-foreground/80">
              {pools.find((pool) => pool.id === address.poolId)?.name ?? "—"}
            </TableCell>
            <TableCell className="text-right">
              {!address.vmId && permissions[`attach:${address.id}`] && (
                <RowAction
                  icon={Link2}
                  label={`Attach ${address.address}`}
                  title="Attach to a VM"
                  busy={busy}
                  onClick={() => onAttach(address)}
                />
              )}
              {address.vmId && permissions[`detach:${address.id}`] && (
                <RowAction
                  icon={Unlink}
                  label={`Detach ${address.address}`}
                  title="Detach from VM"
                  busy={busy}
                  onClick={() => void detach(address, vmName ?? "its VM")}
                />
              )}
              {permissions[`release:${address.id}`] && (
                <RowAction
                  icon={Trash2}
                  destructive
                  label={`Release ${address.address}`}
                  title={
                    address.vmId ? "Detach before releasing" : "Release address"
                  }
                  disabled={!!address.vmId}
                  busy={busy}
                  onClick={() => void release(address)}
                />
              )}
            </TableCell>
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
