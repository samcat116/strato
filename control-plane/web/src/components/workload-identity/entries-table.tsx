"use client";

import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { CopyButton } from "@/components/ui/copy-button";
import type { WorkloadRegistrationEntry } from "@/types/api";
import { SVIDBadge } from "./svid-badge";
import { formatRelative, formatTTL } from "./format";

/** One line that is cut off when it doesn't fit, with all of it on hover. */
function Cut({ children }: { children: string }) {
  return (
    <span className="block truncate" title={children}>
      {children}
    </span>
  );
}

export function EntriesTable({ entries }: { entries: WorkloadRegistrationEntry[] }) {
  return (
    <ResourceTable
      columns={["SPIFFE ID", "Selectors", "Host", "SVID", "TTL", "Expires"]}
      isEmpty={entries.length === 0}
      emptyMessage="No registration entries."
      hasActions={false}
    >
      {entries.map((entry) => (
        <TableRow key={entry.id}>
          <TableCell>
            <div className="flex items-center gap-1">
              <span
                className="max-w-56 truncate font-mono text-xs font-medium text-foreground"
                title={entry.spiffeID}
              >
                {entry.path}
              </span>
              <CopyButton
                value={entry.spiffeID}
                label="Copy SPIFFE ID"
                toastMessage="SPIFFE ID copied"
                className="-my-2"
              />
              {entry.admin && (
                <Badge variant="outline" className="border-warning/40 text-warning">
                  Admin
                </Badge>
              )}
            </div>
          </TableCell>
          <TableCell className="max-w-52 font-mono text-xs text-muted-foreground">
            {entry.selectors.length > 0
              ? entry.selectors.map((selector) => <Cut key={selector}>{selector}</Cut>)
              : "—"}
          </TableCell>
          <TableCell className="max-w-36 font-mono text-xs text-muted-foreground">
            {entry.node ? <Cut>{entry.node}</Cut> : "—"}
          </TableCell>
          <TableCell>
            <div className="flex gap-1">
              {entry.svidTypes.map((type) => (
                <SVIDBadge key={type} type={type} />
              ))}
            </div>
          </TableCell>
          <TableCell className="text-foreground/80">
            {formatTTL(entry.x509TTLSeconds)}
          </TableCell>
          <TableCell className="text-muted-foreground">
            {entry.expiresAt ? formatRelative(entry.expiresAt) : "—"}
          </TableCell>
        </TableRow>
      ))}
    </ResourceTable>
  );
}
