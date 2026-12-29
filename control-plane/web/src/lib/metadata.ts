/** What a resource says about itself in key/value pairs. */
export interface Metadata {
  labels?: Record<string, string>;
  annotations?: Record<string, string>;
}

export type MetadataKind = keyof Metadata;

/** The most pairs of either kind a resource may have. */
export const MAX_METADATA_ENTRIES = 64;

export function sortedEntries(map: Record<string, string> | undefined): [string, string][] {
  return Object.entries(map ?? {}).sort(([left], [right]) => left.localeCompare(right));
}

/** One condition of a list, in the words of the API's `filter` parameter. */
export interface MetadataFilter {
  kind: "label" | "annotation";
  key: string;
  /** The value the key has to have; without one, any value does. */
  value?: string;
  /** Finds what lacks the key instead. */
  missing?: boolean;
}

export function formatMetadataFilter({ kind, key, value, missing }: MetadataFilter): string {
  // The first `=` ends the key, so one in the key is escaped.
  const escaped = key.replace(/[\\=]/g, "\\$&");
  return `${missing ? "!" : ""}${kind}:${escaped}${value === undefined ? "" : `=${value}`}`;
}

/** Null for text that isn't one of the forms the API takes. */
export function parseMetadataFilter(text: string): MetadataFilter | null {
  const match = /^(!?)(label|annotation):((?:\\[\\=]|[^=])+)(?:=([\s\S]*))?$/.exec(text);
  if (!match) return null;
  const [, not, kind, key, value] = match;
  if (not && value !== undefined) return null;
  return {
    kind: kind as MetadataFilter["kind"],
    key: key.replace(/\\([\\=])/g, "$1"),
    ...(value !== undefined && { value }),
    ...(not && { missing: true }),
  };
}

/** Whether `metadata` matches every one of `filters`, as the API decides it. */
export function matchesFilters(metadata: Metadata, filters: MetadataFilter[]): boolean {
  return filters.every(({ kind, key, value, missing }) => {
    const map = (kind === "label" ? metadata.labels : metadata.annotations) ?? {};
    const present = Object.hasOwn(map, key);
    if (missing) return !present;
    return present && (value === undefined || map[key] === value);
  });
}
