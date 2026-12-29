"use client";

import Link from "next/link";
import { LabelBadges, metadataTargets, useLabelSelection } from "@/components/metadata";
import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import { SandboxStatusBadge } from "./sandbox-status-badge";
import { SandboxActions } from "./sandbox-actions";
import { formatMemory } from "@/lib/format-bytes";
import { usePermissions } from "@/lib/hooks/use-permissions";
import type { ActionCheckItem, Sandbox } from "@/types/api";

interface SandboxTableProps {
  sandboxes: Sandbox[];
  /** The whole filtered list, when `sandboxes` is one page of it. */
  allItems?: Sandbox[];
  isLoading?: boolean;
  onRefresh?: () => void;
}

export function SandboxTable({
  sandboxes,
  allItems,
  isLoading,
  onRefresh,
}: SandboxTableProps) {
  const actions = ["start", "stop", "restart", "delete"] as const;
  const { permissions } = usePermissions(sandboxes.flatMap((sandbox): ActionCheckItem[] =>
    actions.map((action) => ({ key: `${sandbox.id}:${action}`, action: `sandbox:${action}`, node: { type: "sandbox", id: sandbox.id } }))
  ));

  const selection = useLabelSelection(sandboxes, metadataTargets.sandbox, allItems);

  return (
    <ResourceTable
      selection={selection.table}
      columns={["Name", "Status", "Image", "vCPUs", "Memory"]}
      isLoading={isLoading}
      isEmpty={sandboxes.length === 0}
      emptyMessage="No sandboxes found. Create one to get started."
    >
      {sandboxes.map((sandbox) => (
        <TableRow key={sandbox.id}>
          {selection.cell(sandbox)}
          <TableCell>
            <Link
              href={`/sandboxes/${sandbox.id}`}
              className="font-medium text-foreground hover:text-info"
            >
              {sandbox.name}
            </Link>
            <LabelBadges labels={sandbox.labels} />
          </TableCell>
          <TableCell>
            <SandboxStatusBadge
              status={sandbox.status}
              sandboxId={sandbox.id}
              exitCode={sandbox.exitCode}
            />
          </TableCell>
          <TableCell className="text-foreground/80 font-mono text-xs truncate max-w-xs">
            {sandbox.image}
          </TableCell>
          <TableCell className="text-foreground/80">{sandbox.cpus}</TableCell>
          <TableCell className="text-foreground/80">
            {formatMemory(sandbox.memory)}
          </TableCell>
          <TableCell className="text-right">
            <SandboxActions sandbox={sandbox} onActionComplete={onRefresh} allowedActions={Object.fromEntries(actions.map((action) => [action, permissions[`${sandbox.id}:${action}`]]))} />
          </TableCell>
        </TableRow>
      ))}
    </ResourceTable>
  );
}
