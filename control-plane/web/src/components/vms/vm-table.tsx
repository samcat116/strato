"use client";

import Link from "next/link";
import { LabelBadges, metadataTargets, useLabelSelection } from "@/components/metadata";
import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import { VMStatusBadge } from "./vm-status-badge";
import { VMActions } from "./vm-actions";
import { usePermissions } from "@/lib/hooks/use-permissions";
import type { ActionCheckItem, VM } from "@/types/api";

interface VMTableProps {
  vms: VM[];
  /** The whole filtered list, when `vms` is one page of it. */
  allItems?: VM[];
  isLoading?: boolean;
  onRefresh?: () => void;
}

export function VMTable({ vms, allItems, isLoading, onRefresh }: VMTableProps) {
  const actions = ["start", "stop", "restart", "pause", "resume", "delete"] as const;
  const { permissions } = usePermissions(vms.flatMap((vm): ActionCheckItem[] =>
    actions.map((action) => ({ key: `${vm.id}:${action}`, action: `vm:${action}`, node: { type: "virtual_machine", id: vm.id } }))
  ));

  const selection = useLabelSelection(vms, metadataTargets.vm, allItems);

  return (
    <ResourceTable
      selection={selection.table}
      columns={["Name", "Status", "CPU", "Memory", "Disk"]}
      isLoading={isLoading}
      isEmpty={vms.length === 0}
      emptyMessage="No virtual machines found. Create one to get started."
    >
      {vms.map((vm) => (
        <TableRow key={vm.id}>
          {selection.cell(vm)}
          <TableCell>
            <Link
              href={`/vms/${vm.id}`}
              className="font-medium text-foreground hover:text-info"
            >
              {vm.name}
            </Link>
            {vm.description && (
              <p className="text-sm text-muted-foreground truncate max-w-xs">
                {vm.description}
              </p>
            )}
            <LabelBadges labels={vm.labels} />
          </TableCell>
          <TableCell>
            <VMStatusBadge status={vm.status} vmId={vm.id} />
          </TableCell>
          <TableCell className="text-foreground/80">
            {vm.cpu} / {vm.maxCpu} cores
          </TableCell>
          <TableCell className="text-foreground/80">{vm.memoryFormatted}</TableCell>
          <TableCell className="text-foreground/80">{vm.diskFormatted}</TableCell>
          <TableCell className="text-right">
            <VMActions vm={vm} onActionComplete={onRefresh} allowedActions={Object.fromEntries(actions.map((action) => [action, permissions[`${vm.id}:${action}`]]))} />
          </TableCell>
        </TableRow>
      ))}
    </ResourceTable>
  );
}
