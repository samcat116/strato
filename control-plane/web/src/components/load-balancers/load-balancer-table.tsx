"use client";

import { useState } from "react";
import { ListChecks, Pencil, Trash2 } from "lucide-react";
import { toast } from "sonner";

import {
  LabelBadges,
  MetadataRowAction,
  metadataTargets,
  useLabelSelection,
} from "@/components/metadata";
import { ResourceTable } from "@/components/ui/resource-table";
import { AccessAction } from "@/components/policies";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import {
  loadBalancersApi,
  type LoadBalancer,
} from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import { usePermissions } from "@/lib/hooks";
import { confirmAction } from "@/providers/confirmation-provider";
import { LoadBalancerStatusBadge } from "./load-balancer-status-badge";

function listenerSummary({ protocol, listeners }: LoadBalancer): string {
  if (listeners.length === 0) return "—";
  const ports = listeners.map((listener) => listener.port).join(", ");
  return `${protocol.toUpperCase()} ${ports}`;
}

function backendSummary({ backends, healthCheck }: LoadBalancer): string {
  if (!healthCheck.enabled || backends.length === 0) {
    return String(backends.length);
  }
  const healthy = backends.filter(
    (backend) => backend.healthStatus === "online"
  ).length;
  return `${healthy} / ${backends.length} healthy`;
}

interface LoadBalancerTableProps {
  loadBalancers: LoadBalancer[];
  /** The whole filtered list, when `loadBalancers` is one page of it. */
  allItems?: LoadBalancer[];
  isLoading: boolean;
  onEdit: (loadBalancer: LoadBalancer) => void;
  onManage: (loadBalancer: LoadBalancer) => void;
  onDeleted: () => void;
}

export function LoadBalancerTable({
  loadBalancers,
  allItems,
  isLoading,
  onEdit,
  onManage,
  onDeleted,
}: LoadBalancerTableProps) {
  const [busyId, setBusyId] = useState<string | null>(null);
  const { permissions } = usePermissions(
    loadBalancers.flatMap((loadBalancer) => {
      const node = { type: "load_balancer" as const, id: loadBalancer.id };
      return [
        {
          key: `update:${loadBalancer.id}`,
          action: "loadbalancer:update",
          node,
        },
        {
          key: `delete:${loadBalancer.id}`,
          action: "loadbalancer:delete",
          node,
        },
      ];
    })
  );

  const remove = async (loadBalancer: LoadBalancer) => {
    const confirmed = await confirmAction({
      title: "Delete load balancer",
      description: `Delete "${loadBalancer.name}"? Clients using ${loadBalancer.vip} lose their connection, and the address is released.`,
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    setBusyId(loadBalancer.id);
    try {
      await loadBalancersApi.delete(loadBalancer.id);
      toast.success(`Load balancer "${loadBalancer.name}" deleted`);
      onDeleted();
    } catch (error) {
      toast.error(errorMessage(error, "Failed to delete load balancer"));
    } finally {
      setBusyId(null);
    }
  };

  const selection = useLabelSelection(loadBalancers, metadataTargets.loadBalancer, allItems);

  return (
    <ResourceTable
      selection={selection.table}
      columns={["Name", "Status", "Address", "Network", "Listeners", "Backends"]}
      isLoading={isLoading}
      isEmpty={loadBalancers.length === 0}
      emptyMessage="No load balancers found. Create one to get started."
    >
      {loadBalancers.map((loadBalancer) => (
        <TableRow key={loadBalancer.id}>
          {selection.cell(loadBalancer)}
          <TableCell>
            <p className="font-medium">{loadBalancer.name}</p>
            {loadBalancer.lastError && (
              <p
                role="alert"
                className="max-w-md text-xs whitespace-normal text-destructive"
              >
                {loadBalancer.lastError}
              </p>
            )}
            <LabelBadges labels={loadBalancer.labels} />
          </TableCell>
          <TableCell>
            <LoadBalancerStatusBadge state={loadBalancer.observedState} />
          </TableCell>
          <TableCell className="font-mono text-foreground/80">
            {loadBalancer.vip}
          </TableCell>
          <TableCell className="text-foreground/80">
            {loadBalancer.logicalNetworkName ?? loadBalancer.logicalNetworkId}
          </TableCell>
          <TableCell className="text-foreground/80">
            {listenerSummary(loadBalancer)}
          </TableCell>
          <TableCell className="text-foreground/80">
            {backendSummary(loadBalancer)}
          </TableCell>
          <TableCell className="text-right">
            <MetadataRowAction target={metadataTargets.loadBalancer(loadBalancer)} />
            <AccessAction
              type="load_balancer"
              id={loadBalancer.id}
              name={loadBalancer.name}
            />
            <RowAction
              icon={ListChecks}
              label={`Manage listeners and backends for ${loadBalancer.name}`}
              title="Listeners and backends"
              onClick={() => onManage(loadBalancer)}
            />
            {permissions[`update:${loadBalancer.id}`] && (
              <RowAction
                icon={Pencil}
                label={`Edit ${loadBalancer.name}`}
                title="Edit load balancer"
                onClick={() => onEdit(loadBalancer)}
              />
            )}
            {permissions[`delete:${loadBalancer.id}`] && (
              <RowAction
                icon={Trash2}
                destructive
                label={`Delete ${loadBalancer.name}`}
                title="Delete load balancer"
                busy={busyId === loadBalancer.id}
                onClick={() => void remove(loadBalancer)}
              />
            )}
          </TableCell>
        </TableRow>
      ))}
    </ResourceTable>
  );
}
