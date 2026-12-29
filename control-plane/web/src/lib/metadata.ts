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

/** A label to look for. Without a value, any value counts. */
export interface LabelTerm {
  key: string;
  value?: string;
}

/** `team=payments` or `team`, as lists, policies and files write it. */
export function formatLabel({ key, value }: LabelTerm): string {
  // The first `=` ends the key, so one in the key is escaped.
  const escaped = key.replace(/[\\=]/g, "\\$&");
  return value === undefined ? escaped : `${escaped}=${value}`;
}

/** Null for text without a key. */
export function parseLabel(text: string): LabelTerm | null {
  const match = /^((?:\\[\\=]|[^=])+)(?:=([\s\S]*))?$/.exec(text);
  if (!match) return null;
  const [, key, value] = match;
  return { key: key.replace(/\\([\\=])/g, "$1"), ...(value !== undefined && { value }) };
}

/** One condition of a list, in the words of the API's `filter` parameter. */
export interface MetadataFilter extends LabelTerm {
  kind: "label" | "annotation";
  /** Finds what lacks the key instead. */
  missing?: boolean;
}

export function formatMetadataFilter({ kind, missing, ...label }: MetadataFilter): string {
  return `${missing ? "!" : ""}${kind}:${formatLabel(label)}`;
}

/** Null for text that isn't one of the forms the API takes. */
export function parseMetadataFilter(text: string): MetadataFilter | null {
  const match = /^(!?)(label|annotation):([\s\S]*)$/.exec(text);
  const label = match && parseLabel(match[3]);
  if (!label) return null;
  const [, not, kind] = match;
  if (not && label.value !== undefined) return null;
  return {
    kind: kind as MetadataFilter["kind"],
    ...label,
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
