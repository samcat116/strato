import type { ReactNode } from "react";

import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";

/**
 * The table frame resource lists share: skeleton rows while loading, a message
 * when there is nothing to list, and a right-aligned Actions column.
 */
export function ResourceTable({
  columns,
  isLoading,
  isEmpty,
  emptyMessage,
  hasActions = true,
  children,
}: {
  /** Column headings, without the trailing Actions column. */
  columns: string[];
  isLoading: boolean;
  isEmpty: boolean;
  emptyMessage: ReactNode;
  /** Set to false for a read-only table. */
  hasActions?: boolean;
  children: ReactNode;
}) {
  if (isLoading) {
    return (
      <div className="space-y-2">
        {[0, 1, 2].map((row) => (
          <Skeleton key={row} className="h-12 w-full bg-muted" />
        ))}
      </div>
    );
  }

  if (isEmpty) {
    return (
      <div className="py-8 text-center text-muted-foreground">
        {emptyMessage}
      </div>
    );
  }

  return (
    <Table>
      <TableHeader className="bg-background">
        <TableRow className="hover:bg-transparent">
          {columns.map((column) => (
            <TableHead key={column} className="text-muted-foreground">
              {column}
            </TableHead>
          ))}
          {hasActions && (
            <TableHead className="text-right text-muted-foreground">
              Actions
            </TableHead>
          )}
        </TableRow>
      </TableHeader>
      <TableBody>{children}</TableBody>
    </Table>
  );
}
