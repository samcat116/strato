"use client";

import { useState, type ReactNode } from "react";
import { Tags } from "lucide-react";

import { Button } from "@/components/ui/button";
import { TableCell } from "@/components/ui/table";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { BulkLabelDialog } from "./bulk-label-dialog";
import type { MetadataTarget } from "./metadata-target";

/** What a table with `useLabelSelection` draws. */
export interface LabelSelection<T> {
  /** For `ResourceTable`: the checkbox above the column, and the bar. */
  table: { header: ReactNode; bar: ReactNode } | undefined;
  /** The first cell of an item's row. */
  cell: (item: T) => ReactNode;
}

/** Which of `targets` the user may label, which takes updating them as well. */
function useLabelPermissions(targets: MetadataTarget[]) {
  const { permissions } = usePermissions(
    targets.flatMap(({ node, action }) =>
      ["label:manage", action].map((one) => ({ key: `${one}:${node.id}`, action: one, node }))
    )
  );
  const may = ({ node, action }: MetadataTarget) =>
    permissions[`label:manage:${node.id}`] && permissions[`${action}:${node.id}`];
  return { may, allowed: targets.filter(may) };
}

const checkbox = "size-4 align-middle accent-primary";

/**
 * Lets the user pick rows and label them all at once. Labels aren't inherited,
 * so this is how everything in a project gets one.
 *
 * Draws nothing for somebody who may not change the labels of any row on the
 * page. `allItems` is the filtered list behind the page, for selecting all of it
 * that the user may label.
 */
export function useLabelSelection<T>(
  items: T[],
  target: (item: T) => MetadataTarget,
  allItems: T[] = items
): LabelSelection<T> {
  const [selected, setSelected] = useState<ReadonlySet<string>>(new Set());
  const [open, setOpen] = useState(false);
  const { may, allowed } = useLabelPermissions(items.map(target));
  const pageChosen = allowed.length > 0 && allowed.every(({ node }) => selected.has(node.id));
  // The other pages are asked about only once they can be selected.
  const all = allItems.map(target);
  const selectable = useLabelPermissions(pageChosen ? all : []).allowed;
  if (allowed.length === 0) return { table: undefined, cell: () => null };

  // Only what the list still shows: a filter or a delete takes rows out.
  const chosen = all.filter(({ node }) => selected.has(node.id));
  const change = (ids: string[], add: boolean) => {
    const next = new Set(selected);
    for (const id of ids) {
      if (add) next.add(id);
      else next.delete(id);
    }
    setSelected(next);
  };

  return {
    table: {
      header: (
        <input
          type="checkbox"
          aria-label="Select all on this page"
          className={checkbox}
          checked={pageChosen}
          ref={(element) => {
            if (element) element.indeterminate = chosen.length > 0 && !pageChosen;
          }}
          onChange={(event) =>
            change(
              allowed.map(({ node }) => node.id),
              event.target.checked
            )
          }
        />
      ),
      bar: chosen.length > 0 && (
        <div
          role="toolbar"
          aria-label="Selected rows"
          className="mb-3 flex flex-wrap items-center gap-2 rounded-md border bg-muted/50 px-3 py-2 text-sm"
        >
          <span className="mr-auto">{chosen.length} selected</span>
          {pageChosen && chosen.length < selectable.length && (
            <Button
              type="button"
              variant="ghost"
              size="sm"
              onClick={() =>
                change(
                  selectable.map(({ node }) => node.id),
                  true
                )
              }
            >
              Select All {selectable.length}
            </Button>
          )}
          <Button type="button" variant="ghost" size="sm" onClick={() => setSelected(new Set())}>
            Clear
          </Button>
          <Button type="button" size="sm" onClick={() => setOpen(true)}>
            <Tags className="h-4 w-4" />
            Change Labels
          </Button>
          {open && <BulkLabelDialog targets={chosen} onClose={() => setOpen(false)} />}
        </div>
      ),
    },
    cell: (item) => {
      const one = target(item);
      const { node, name } = one;
      return (
        <TableCell className="w-8">
          {may(one) && (
            <input
              type="checkbox"
              aria-label={`Select ${name}`}
              className={checkbox}
              checked={selected.has(node.id)}
              onChange={(event) => change([node.id], event.target.checked)}
            />
          )}
        </TableCell>
      );
    },
  };
}
