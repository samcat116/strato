"use client";

import { useState } from "react";
import { useQueryClient } from "@tanstack/react-query";

import { CheckboxField } from "@/components/ui/checkbox-field";
import { FormDialog } from "@/components/ui/form-dialog";
import { errorMessage } from "@/lib/errors";
import { useLabelKeys } from "@/lib/hooks/use-label-keys";
import { invalidateMetadata } from "./metadata-dialog";
import { foreignLocks, MetadataEntriesEditor } from "./metadata-fields";
import type { MetadataTarget } from "./metadata-target";
import { draftEntry, entriesToMap } from "./use-metadata-draft";

/** How many resources are changed at the same time. */
const CONCURRENCY = 5;

/**
 * Sets and removes labels on several resources. Each keeps its other labels:
 * they are read again just before the change, not taken from the list.
 */
async function relabel(
  targets: MetadataTarget[],
  set: Record<string, string>,
  remove: ReadonlySet<string>
): Promise<{ target: MetadataTarget; error: unknown }[]> {
  const failures: { target: MetadataTarget; error: unknown }[] = [];
  const queue = [...targets];
  const work = async () => {
    for (let target = queue.shift(); target; target = queue.shift()) {
      try {
        const { labels = {} } = await target.load();
        const next = Object.fromEntries(
          Object.entries({ ...labels, ...set }).filter(([key]) => !remove.has(key))
        );
        const unchanged =
          Object.keys(next).length === Object.keys(labels).length &&
          Object.entries(next).every(([key, value]) => labels[key] === value);
        if (!unchanged) await target.save({ labels: next });
      } catch (error) {
        failures.push({ target, error });
      }
    }
  };
  await Promise.all(Array.from({ length: CONCURRENCY }, work));
  return failures;
}

export function BulkLabelDialog({
  targets: selected,
  onClose,
}: {
  targets: MetadataTarget[];
  onClose: () => void;
}) {
  const client = useQueryClient();
  // The list refreshes underneath; the dialog is about what was picked.
  const [targets] = useState(selected);
  const [entries, setEntries] = useState(() => [draftEntry()]);
  const [removed, setRemoved] = useState<ReadonlySet<string>>(new Set());
  const suggestions = useLabelKeys(targets[0]?.place);

  const counts = new Map<string, number>();
  for (const { metadata } of targets) {
    for (const key of Object.keys(metadata.labels ?? {})) {
      counts.set(key, (counts.get(key) ?? 0) + 1);
    }
  }
  const noun = targets.length === 1 ? targets[0].noun : `${targets[0].noun}s`;

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      size="lg"
      title={`Change Labels of ${targets.length} ${noun}`}
      description="Labels you don't name here stay as they are."
      submitLabel="Change Labels"
      disabled={removed.size === 0 && entries.every(({ key, value }) => !key && !value)}
      successMessage={`Labels of ${targets.length} ${noun} changed`}
      errorFallback="Failed to change labels"
      onSubmit={async () => {
        const set = entriesToMap(entries, "label");
        const both = Object.keys(set).find((key) => removed.has(key));
        if (both !== undefined) throw new Error(`"${both}" can't be both set and removed`);
        const failures = await relabel(targets, set, removed);
        await invalidateMetadata(client, targets);
        if (failures.length > 0) {
          const [{ target, error }] = failures;
          throw new Error(
            `${failures.length} of ${targets.length} ${noun} couldn't be changed. ` +
              `${target.name}: ${errorMessage(error, "the request failed")}`
          );
        }
      }}
    >
      <div className="space-y-2">
        <h3 className="text-sm font-medium">Set</h3>
        <MetadataEntriesEditor
          kind="labels"
          hideHeading
          entries={entries}
          onChange={setEntries}
          suggestions={suggestions}
        />
      </div>
      {counts.size > 0 && (
        <fieldset className="space-y-2">
          <legend className="mb-2 text-sm font-medium">Remove</legend>
          <div className="grid max-h-40 gap-2 overflow-y-auto sm:grid-cols-2">
            {[...counts].sort().map(([key, count]) => {
              const [lock] = foreignLocks(suggestions.find((suggestion) => suggestion.key === key));
              return (
                <CheckboxField
                  key={key}
                  id={`remove-label-${key}`}
                  label={
                    <span className="font-mono">
                      {key} <span className="text-muted-foreground">on {count}</span>
                    </span>
                  }
                  hint={lock && `Locked at ${lock.place.name}`}
                  disabled={!!lock}
                  checked={removed.has(key)}
                  onCheckedChange={(checked) => {
                    const next = new Set(removed);
                    if (checked) next.add(key);
                    else next.delete(key);
                    setRemoved(next);
                  }}
                />
              );
            })}
          </div>
        </fieldset>
      )}
    </FormDialog>
  );
}
