import { useCallback, useState } from "react";
import { toast } from "sonner";

import { changedFields } from "@/lib/changed-fields";
import { errorMessage } from "@/lib/errors";
import { sortedEntries, type Metadata, type MetadataKind } from "@/lib/metadata";

export interface DraftEntry {
  id: number;
  key: string;
  value: string;
  /** Put there by the form, and not touched since. */
  filled?: boolean;
}

let nextID = 0;

export function draftEntry(key = "", value = ""): DraftEntry {
  return { id: nextID++, key, value };
}

/** The map that rows spell out. Throws, in words for the user, when they can't. */
export function entriesToMap(entries: DraftEntry[], noun: string): Record<string, string> {
  const map = new Map<string, string>();
  for (const { key, value } of entries) {
    // A row that was added and never filled in.
    if (!key && !value) continue;
    if (!key) throw new Error(`The ${noun} with the value "${value}" needs a key`);
    if (map.has(key)) throw new Error(`The ${noun} "${key}" appears more than once`);
    map.set(key, value);
  }
  return Object.fromEntries(map);
}

const mapsOf = ({ labels, annotations }: Metadata) => ({
  labels: Object.fromEntries(sortedEntries(labels)),
  annotations: Object.fromEntries(sortedEntries(annotations)),
});

const rowsOf = ({ labels, annotations }: Metadata): Record<MetadataKind, DraftEntry[]> => ({
  labels: sortedEntries(labels).map(([key, value]) => draftEntry(key, value)),
  annotations: sortedEntries(annotations).map(([key, value]) => draftEntry(key, value)),
});

/**
 * The labels and annotations being typed in a form.
 *
 * `initial` is what the form opens with: nothing for a new resource, and for a
 * copy the source's, which the copy keeps unless the user changes them.
 */
export function useMetadataDraft(initial: Metadata = {}) {
  const [opened, setOpened] = useState(() => mapsOf(initial));
  const [entries, setEntries] = useState(() => rowsOf(initial));
  const [resets, setResets] = useState(0);
  // Labels that the user took out, so that they aren't filled in again.
  const [refused, setRefused] = useState<string[]>([]);
  // Whether the labels to fill in are still on their way.
  const [awaitsLabels, setAwaitsLabels] = useState(false);

  /**
   * Starts a new resource with these labels, in place of the ones filled in
   * before. What the user typed stays.
   */
  const fillLabels = useCallback(
    (labels: Record<string, string>) =>
      setEntries((current) => {
        const typed = current.labels.filter(({ filled }) => !filled);
        const added = sortedEntries(labels)
          .filter(([key]) => !refused.includes(key) && !typed.some((entry) => entry.key === key))
          .map(([key, value]) => ({ ...draftEntry(key, value), filled: true }));
        return { ...current, labels: [...added, ...typed] };
      }),
    [refused]
  );

  /**
   * What to send: only the maps the user changed. Throws when a key is
   * missing or doubled, or the labels to fill in haven't arrived, so call it
   * where a failed request is reported.
   */
  const changes = (): Metadata => {
    if (awaitsLabels) {
      throw new Error("The labels of your groups are still loading. Try again in a moment.");
    }
    return changedFields(
      opened,
      mapsOf({
        labels: entriesToMap(entries.labels, "label"),
        annotations: entriesToMap(entries.annotations, "annotation"),
      })
    );
  };

  return {
    entries,
    setEntries(kind: MetadataKind, next: DraftEntry[]) {
      setEntries((current) => ({ ...current, [kind]: next }));
      if (kind !== "labels") return;
      const gone = entries.labels.filter(({ key }) => key && !next.some((entry) => entry.key === key));
      if (gone.length > 0) setRefused((keys) => [...keys, ...gone.map(({ key }) => key)]);
    },
    fillLabels,
    setAwaitsLabels,
    /** How often it started over. */
    resets,
    changes,
    /** The same for a form that checks itself: says what is wrong and gives nothing. */
    checkedChanges(): Metadata | undefined {
      try {
        return changes();
      } catch (error) {
        toast.error(errorMessage(error, "Check the labels and annotations"));
        return undefined;
      }
    },
    /** Starts over, with nothing or with what another source would pass on. */
    reset(next: Metadata = {}) {
      setOpened(mapsOf(next));
      setEntries(rowsOf(next));
      setRefused([]);
      setResets((count) => count + 1);
    },
  };
}

export type MetadataDraft = ReturnType<typeof useMetadataDraft>;
