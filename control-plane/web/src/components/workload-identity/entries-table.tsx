"use client";

import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { CopyButton } from "@/components/ui/copy-button";
import type { WorkloadRegistrationEntry } from "@/types/api";
import { SVIDBadge } from "./svid-badge";
import { formatRelative, formatTTL } from "./format";

interface EntriesTableProps {
  entries: WorkloadRegistrationEntry[];
  isLoading?: boolean;
  /** Whether any filter is active — changes the empty-state copy. */
  filtered?: boolean;
}

export function EntriesTable({ entries, isLoading, filtered }: EntriesTableProps) {
  return (
    <ResourceTable
      columns={["SPIFFE ID", "Selectors", "SVID", "TTL", "Expires", "Node"]}
      isLoading={isLoading}
      isEmpty={entries.length === 0}
      emptyMessage={
        filtered
          ? "No entries match the current filters."
          : "No registration entries. Workloads appear here once SPIRE issues their identities."
      }
    >
      {entries.map((entry) => {
        const trimmedPath = entry.path.replace(/^\//, "");
        return (
          <TableRow key={entry.id}>
            <TableCell className="max-w-[240px]">
              <div className="flex items-center gap-2">
                <span className="h-2 w-2 shrink-0 rounded-full bg-success" aria-hidden />
                <span
                  className="truncate font-mono text-[13px] font-medium text-foreground"
                  title={entry.spiffeID}
                >
                  <span className="text-muted-foreground/60">…/</span>
                  {trimmedPath}
                </span>
                {entry.admin && (
                  <Badge
                    variant="outline"
                    className="border-warning/40 text-warning text-[10px] px-1.5 py-0"
                  >
                    admin
                  </Badge>
                )}
              </div>
            </TableCell>
            <TableCell className="max-w-[220px]">
              <span
                className="truncate block font-mono text-xs text-muted-foreground"
                title={entry.selectors.join(", ")}
              >
                {entry.selectors.length > 0 ? entry.selectors.join(", ") : "—"}
              </span>
            </TableCell>
            <TableCell>
              <div className="flex gap-1">
                {entry.svidTypes.map((type) => (
                  <SVIDBadge key={type} type={type} />
                ))}
              </div>
            </TableCell>
            <TableCell className="font-mono text-xs text-foreground/80">
              {formatTTL(entry.x509TTLSeconds)}
            </TableCell>
            <TableCell className="font-mono text-xs text-muted-foreground">
              {entry.expiresAt ? formatRelative(entry.expiresAt) : "—"}
            </TableCell>
            <TableCell className="font-mono text-xs text-foreground/80">
              {entry.node ?? "—"}
            </TableCell>
            <TableCell className="text-right">
              <CopyButton
                value={entry.spiffeID}
                label="Copy SPIFFE ID"
                toastMessage="SPIFFE ID copied"
              />
            </TableCell>
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
