"use client";

import { useEffect, useId, type ReactNode } from "react";
import { Lock, Plus, ShieldCheck, Trash2 } from "lucide-react";

import { Button } from "@/components/ui/button";
import { InfoTip } from "@/components/ui/info-tip";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { Textarea } from "@/components/ui/textarea";
import {
  useLabelKeys,
  useOwnLabels,
  type LabelKey,
  type LabelPlace,
  type OwnLabel,
} from "@/lib/hooks/use-label-keys";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { MAX_METADATA_ENTRIES, sortedEntries, type MetadataKind } from "@/lib/metadata";
import type { IAMNode } from "@/types/api";
import { draftEntry, type DraftEntry, type MetadataDraft } from "./use-metadata-draft";

const KINDS = {
  labels: {
    title: "Labels",
    noun: "label",
    purpose: "For deciding who gets access",
    info: "Labels are for access rules, so changing one takes its own permission and every change is recorded. Nothing is inherited: a project's labels don't apply to what is in it.",
    example: { key: "team", value: "web" },
  },
  annotations: {
    title: "Annotations",
    noun: "annotation",
    purpose: "For your own notes",
    info: "Whoever can edit this can change its annotations. They never affect access. Values may span more than one line.",
    example: { key: "owner", value: "Kim" },
  },
} as const;

export function MetadataHeading({
  kind,
  note,
  action,
}: {
  kind: MetadataKind;
  /** Something about this resource's labels or annotations in particular. */
  note?: string;
  action?: ReactNode;
}) {
  const { title, purpose, info } = KINDS[kind];
  return (
    <div className="flex min-h-8 items-center justify-between gap-2">
      <div className="flex min-w-0 flex-wrap items-center gap-x-1.5">
        <span className="text-sm leading-none font-medium text-foreground">{title}</span>
        <InfoTip label={title}>
          {info}
          {note && ` ${note}`}
        </InfoTip>
        <span className="text-xs text-muted-foreground">{purpose}</span>
      </div>
      {action}
    </div>
  );
}

/** The locks on a label that somebody else holds, so that keep the user from changing it. */
export function foreignLocks(suggestion: LabelKey | undefined) {
  return (suggestion?.locks ?? []).filter(({ canManage }) => !canManage);
}

/** What there is to know about a key before giving it a value. */
function KeyHint({ kind, suggestion }: { kind: MetadataKind; suggestion: LabelKey }) {
  if (kind === "annotations") {
    return suggestion.usedInRules ? (
      <Hint icon={ShieldCheck}>
        Access rules read the label <code>{suggestion.key}</code>, not this annotation.
      </Hint>
    ) : null;
  }
  const [foreign] = foreignLocks(suggestion);
  const lock = foreign ?? suggestion.locks?.[0];
  return (
    <>
      {lock && (
        <Hint icon={Lock}>
          Locked at {lock.place.name}.{foreign && " Changing it takes permission there."}
        </Hint>
      )}
      {suggestion.usedInRules && <Hint icon={ShieldCheck}>Used by access rules.</Hint>}
    </>
  );
}

function Hint({ icon: Icon, children }: { icon: typeof Lock; children: ReactNode }) {
  return (
    <span className="inline-flex items-center gap-1">
      <Icon aria-hidden className="h-3 w-3 shrink-0" />
      <span>{children}</span>
    </span>
  );
}

/** The rows of one kind, for typing keys and values into. */
export function MetadataEntriesEditor({
  kind,
  entries,
  onChange,
  suggestions = [],
  current,
  hideHeading = false,
  note,
}: {
  kind: MetadataKind;
  entries: DraftEntry[];
  onChange: (entries: DraftEntry[]) => void;
  /** The labels in use, also for annotations, to say when a key is a label. */
  suggestions?: LabelKey[];
  /** The labels it has now. Those that others locked can't be edited. */
  current?: Record<string, string>;
  hideHeading?: boolean;
  note?: string;
}) {
  const listID = useId();
  const suggestsKeys = kind === "labels" && suggestions.length > 0;
  const { title, noun, example } = KINDS[kind];
  const name = noun[0].toUpperCase() + noun.slice(1);
  const update = (id: number, change: Partial<DraftEntry>) =>
    onChange(entries.map((entry) => (entry.id === id ? { ...entry, ...change, filled: false } : entry)));
  const add = (
    <Button
      type="button"
      variant="outline"
      size="sm"
      disabled={entries.length >= MAX_METADATA_ENTRIES}
      onClick={() => onChange([...entries, draftEntry()])}
    >
      <Plus className="h-4 w-4" />
      Add {name}
    </Button>
  );

  return (
    <div role="group" aria-label={title} className="space-y-2">
      {hideHeading ? add : <MetadataHeading kind={kind} note={note} action={add} />}
      {suggestsKeys && (
        <datalist id={listID}>
          {suggestions.map((suggestion) => (
            <option
              key={suggestion.key}
              value={suggestion.key}
              label={
                foreignLocks(suggestion).length > 0
                  ? `${suggestion.key} (locked)`
                  : suggestion.usedInRules
                    ? `${suggestion.key} (used by access rules)`
                    : undefined
              }
            />
          ))}
        </datalist>
      )}
      {entries.map((entry, index) => {
        const suggestion = suggestions.find(({ key }) => key === entry.key);
        const values = kind === "labels" ? (suggestion?.values ?? []) : [];
        const locked =
          kind === "labels" &&
          current?.[entry.key] === entry.value &&
          foreignLocks(suggestion).length > 0;
        const valueProps = {
          value: entry.value,
          disabled: locked,
          "aria-label": `${name} ${index + 1} value`,
          placeholder: example.value,
        };
        return (
          <div
            key={entry.id}
            className="grid grid-cols-[minmax(0,1fr)_minmax(0,1.3fr)_auto] items-start gap-2"
          >
            <Input
              value={entry.key}
              disabled={locked}
              onChange={(event) => update(entry.id, { key: event.target.value })}
              aria-label={`${name} ${index + 1} key`}
              placeholder={example.key}
              list={suggestsKeys ? listID : undefined}
              autoComplete="off"
              className="font-mono"
            />
            {/* An input would drop the line breaks of a value that has some. */}
            {kind === "annotations" || entry.value.includes("\n") ? (
              <Textarea
                {...valueProps}
                onChange={(event) => update(entry.id, { value: event.target.value })}
                rows={Math.min(entry.value.split("\n").length, 5)}
                className="min-h-9 resize-y py-1.5 font-mono"
              />
            ) : (
              <>
                <Input
                  {...valueProps}
                  onChange={(event) => update(entry.id, { value: event.target.value })}
                  list={values.length > 0 ? `${listID}-${entry.id}` : undefined}
                  autoComplete="off"
                  className="font-mono"
                />
                {values.length > 0 && (
                  <datalist id={`${listID}-${entry.id}`}>
                    {values.map((value) => (
                      <option key={value} value={value} />
                    ))}
                  </datalist>
                )}
              </>
            )}
            <Button
              type="button"
              variant="ghost"
              size="icon"
              aria-label={`Remove ${noun} ${index + 1}`}
              disabled={locked}
              onClick={() => onChange(entries.filter(({ id }) => id !== entry.id))}
            >
              <Trash2 className="h-4 w-4" />
            </Button>
            {suggestion && (
              <div className="col-span-full flex flex-wrap gap-x-3 text-xs text-muted-foreground empty:hidden">
                <KeyHint kind={kind} suggestion={suggestion} />
              </div>
            )}
          </div>
        );
      })}
    </div>
  );
}

/** The pairs of one kind, for reading. */
export function MetadataPairs({
  kind,
  pairs,
  note,
  empty,
}: {
  kind: MetadataKind;
  pairs: Record<string, string> | undefined;
  note?: string;
  empty?: ReactNode;
}) {
  const entries = sortedEntries(pairs);
  const { title, noun } = KINDS[kind];
  return (
    <div role="group" aria-label={title} className="space-y-1">
      <MetadataHeading kind={kind} note={note} />
      {entries.length > 0 ? (
        <ul className="flex flex-wrap gap-1.5">
          {entries.map(([key, value]) => (
            <li
              key={key}
              className="max-w-full rounded-md border bg-secondary px-2 py-0.5 font-mono text-xs break-all whitespace-pre-wrap text-secondary-foreground"
            >
              <span className="text-muted-foreground">{key}</span>={value}
            </li>
          ))}
        </ul>
      ) : (
        <p className="text-sm text-muted-foreground">{empty ?? `No ${noun}s`}</p>
      )}
    </div>
  );
}

/**
 * The labels that the user's groups have, to choose from for a new resource: all
 * that somebody may set who can't change labels.
 */
function OwnLabelFields({
  labels,
  draft,
}: {
  labels: OwnLabel[];
  draft: MetadataDraft;
}) {
  const id = useId();
  const entries = draft.entries.labels;
  return (
    <div className="space-y-2">
      {labels.map(({ key, values, usedInPolicies }, index) => {
        const value = entries.find((entry) => entry.key === key)?.value;
        const chosen = value === undefined ? "" : String(values.indexOf(value));
        return (
          <div key={key} className="space-y-1">
            <div className="grid grid-cols-[minmax(0,1fr)_minmax(0,1.3fr)] items-center gap-2">
              <label htmlFor={`${id}-${index}`} className="truncate font-mono text-sm">
                {key}
              </label>
              <NativeSelect
                id={`${id}-${index}`}
                value={chosen}
                onChange={({ target }) => {
                  const others = entries.filter((entry) => entry.key !== key);
                  draft.setEntries(
                    "labels",
                    target.value === ""
                      ? others
                      : [...others, draftEntry(key, values[Number(target.value)])]
                  );
                }}
              >
                <option value="">Not set</option>
                {values.map((known, position) => (
                  <option key={known} value={position}>
                    {known || "(empty)"}
                  </option>
                ))}
              </NativeSelect>
            </div>
            {usedInPolicies && value === undefined && (
              <p className="text-xs text-muted-foreground">
                Policies here go by this label. Without it, they may not give you access.
              </p>
            )}
          </div>
        );
      })}
    </div>
  );
}

/**
 * Labels first, then annotations, for a form. Whoever may not change one of the
 * two sees it without being able to edit it.
 */
export function MetadataFields({
  draft,
  node,
  place = node,
  labels,
  labelsNote,
  annotations,
  mayAnnotate = true,
  note,
  mayLabel = false,
  columns = false,
}: {
  draft: MetadataDraft;
  /** Where setting labels is decided: the resource, or what it is created in. */
  node: IAMNode | undefined;
  /** The project or organization whose labels to suggest. */
  place?: LabelPlace;
  /** The labels it has now. */
  labels?: Record<string, string>;
  labelsNote?: string;
  /** The annotations it has now, for whoever may only change its labels. */
  annotations?: Record<string, string>;
  mayAnnotate?: boolean;
  /** The same for the annotations. */
  note?: string;
  /** For what nobody grants permission on yet, such as a new organization. */
  mayLabel?: boolean;
  /** Side by side, for a wide form. */
  columns?: boolean;
}) {
  const { permissions, isLoading } = usePermissions(
    node ? [{ key: "label", action: "label:manage", node }] : []
  );
  const suggestions = useLabelKeys(permissions.label ? place : undefined);

  // Something new, which has no labels yet, and not a copy, which has its source's.
  const isNew = labels === undefined && place?.type === "project";
  const {
    labels: own,
    isLoading: ownLoading,
    isError: ownFailed,
  } = useOwnLabels(isNew ? place.id : undefined, node);
  const { fillLabels, setAwaitsLabels, resets } = draft;
  // Without them, the new resource could be out of its creator's reach.
  useEffect(() => {
    setAwaitsLabels(ownLoading);
    return () => setAwaitsLabels(false);
  }, [ownLoading, setAwaitsLabels]);
  useEffect(() => {
    if (!own) return;
    const clear = own.filter(({ prefill }) => prefill);
    fillLabels(Object.fromEntries(clear.map(({ key, values }) => [key, values[0]])));
  }, [own, fillLabels, resets]);

  const mayChange = mayLabel || permissions.label;
  const undecided = (own ?? []).filter(
    ({ key, usedInPolicies, prefill }) =>
      usedInPolicies && !prefill && !draft.entries.labels.some((entry) => entry.key === key)
  );
  const refusal = !isLoading && "You don't have permission to change labels here.";
  const hasLabels = Object.keys(labels ?? {}).length > 0;

  return (
    <div className={columns ? "grid gap-4 sm:grid-cols-2" : "space-y-4"}>
      {mayChange ? (
        <div className="space-y-2">
          <MetadataEntriesEditor
            kind="labels"
            entries={draft.entries.labels}
            onChange={(entries) => draft.setEntries("labels", entries)}
            suggestions={suggestions}
            current={labels}
            note={labelsNote}
          />
          {undecided.length > 0 && <OwnLabelFields labels={undecided} draft={draft} />}
        </div>
      ) : isNew && own && own.length > 0 ? (
        <div role="group" aria-label={KINDS.labels.title} className="space-y-2">
          <MetadataHeading
            kind="labels"
            note="You can set the labels that your groups have. Changing them later takes permission."
          />
          <OwnLabelFields labels={own} draft={draft} />
        </div>
      ) : (
        <div className="space-y-1">
          <MetadataPairs kind="labels" pairs={labels} note={labelsNote} empty={refusal || undefined} />
          {hasLabels && refusal && <p className="text-xs text-muted-foreground">{refusal}</p>}
        </div>
      )}
      {ownFailed && (
        <p className="text-xs text-muted-foreground sm:col-span-full">
          The labels of your groups couldn&apos;t be loaded, so none are filled in. If policies here go by
          labels, you may not have access to what you create.
        </p>
      )}
      {mayAnnotate ? (
        <MetadataEntriesEditor
          kind="annotations"
          entries={draft.entries.annotations}
          onChange={(entries) => draft.setEntries("annotations", entries)}
          suggestions={suggestions}
          note={note}
        />
      ) : (
        <MetadataPairs kind="annotations" pairs={annotations} note={note} />
      )}
    </div>
  );
}
