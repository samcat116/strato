import type { ReactNode } from "react";

import { Skeleton } from "@/components/ui/skeleton";
import {
  Table,
  TableBody,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { cn } from "@/lib/utils";

/**
 * A heading, or one with options: `align` for numbers, and `hidden` for a
 * column whose heading only assistive technology needs. `false` leaves the
 * column out.
 */
export type ResourceColumn =
  | string
  | { label: string; align?: "right"; hidden?: boolean }
  | false;

/**
 * The table frame resource lists share: skeleton rows while loading, a message
 * when there is nothing to list, and a right-aligned Actions column.
 */
export function ResourceTable({
  columns,
  isLoading,
  loadingLabel = "Loading",
  isEmpty,
  emptyMessage,
  hasActions = true,
  selection,
  children,
}: {
  /** Column headings, without the trailing Actions column. */
  columns: ResourceColumn[];
  isLoading?: boolean;
  /** Names the loading state for assistive technology. */
  loadingLabel?: string;
  isEmpty: boolean;
  emptyMessage: ReactNode;
  /** Set to false for a read-only table. */
  hasActions?: boolean;
  /**
   * From `useLabelSelection`, for picking rows. Each row then starts with the
   * hook's `cell`.
   */
  selection?: { header: ReactNode; bar: ReactNode };
  children: ReactNode;
}) {
  if (isLoading) {
    return (
      <div className="space-y-2" role="status" aria-label={loadingLabel}>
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

  const table = (
    <Table>
      <TableHeader className="bg-background">
        <TableRow className="hover:bg-transparent">
          {selection && <TableHead className="w-8">{selection.header}</TableHead>}
          {columns.map((column) => {
            if (!column) return null;
            const { label, align, hidden } =
              typeof column === "string"
                ? { label: column, align: undefined, hidden: false }
                : column;
            return (
              <TableHead
                key={label}
                className={cn(
                  "text-muted-foreground",
                  align === "right" && "text-right"
                )}
              >
                {hidden ? <span className="sr-only">{label}</span> : label}
              </TableHead>
            );
          })}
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
  return selection ? (
    <>
      {selection.bar}
      {table}
    </>
  ) : (
    table
  );
}
