"use client";

import { useId, useState } from "react";
import { Plus, Tags, X } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { cn } from "@/lib/utils";
import { formatMetadataFilter, type Metadata, type MetadataFilter } from "@/lib/metadata";

type Condition = "is" | "present" | "missing";

const CONDITIONS: Record<Condition, string> = {
  is: "is",
  present: "has any value",
  missing: "isn't set",
};

/** Finds the resources in a list by their labels and annotations. */
export function MetadataFilterBar({
  filters,
  onChange,
  items,
  className,
}: {
  filters: MetadataFilter[];
  onChange: (filters: MetadataFilter[]) => void;
  /** The whole list, whose keys and values are suggested. */
  items: Metadata[];
  className?: string;
}) {
  const [open, setOpen] = useState(false);
  const [kind, setKind] = useState<MetadataFilter["kind"]>("label");
  const [key, setKey] = useState("");
  const [condition, setCondition] = useState<Condition>("is");
  const [value, setValue] = useState("");
  const listID = useId();

  const maps = open ? items.map((item) => item[`${kind}s`] ?? {}) : [];
  const keys = [...new Set(maps.flatMap((map) => Object.keys(map)))].sort();
  const values = [
    ...new Set(maps.flatMap((map) => (Object.hasOwn(map, key) ? [map[key]] : []))),
  ].sort();

  const add = () => {
    if (!key) return;
    const filter: MetadataFilter = {
      kind,
      key,
      ...(condition === "is" && { value }),
      ...(condition === "missing" && { missing: true }),
    };
    const text = formatMetadataFilter(filter);
    if (!filters.some((other) => formatMetadataFilter(other) === text)) {
      onChange([...filters, filter]);
    }
    setKey("");
    setValue("");
  };

  return (
    <div className={cn("flex min-w-0 flex-wrap items-center gap-2", className)}>
      <Button
        type="button"
        variant="outline"
        aria-expanded={open}
        onClick={() => setOpen(!open)}
      >
        <Tags className="h-4 w-4" />
        Filter by Label
      </Button>
      {filters.map((filter) => {
        const text = formatMetadataFilter(filter);
        return (
          <span
            key={text}
            className="inline-flex max-w-full items-center gap-1 rounded-full border bg-secondary py-0.5 pr-1 pl-2.5 font-mono text-xs text-secondary-foreground"
          >
            <span className="truncate" title={text}>
              {text}
            </span>
            <button
              type="button"
              aria-label={`Remove filter ${text}`}
              onClick={() => onChange(filters.filter((other) => other !== filter))}
              className="rounded-full p-0.5 text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring"
            >
              <X className="size-3" />
            </button>
          </span>
        );
      })}
      {open && (
        <form
          role="group"
          aria-label="New filter"
          className="flex w-full flex-wrap items-center gap-2"
          onSubmit={(event) => {
            event.preventDefault();
            add();
          }}
        >
          <NativeSelect
            aria-label="Filter by"
            className="w-36"
            value={kind}
            onChange={(event) => setKind(event.target.value as MetadataFilter["kind"])}
          >
            <option value="label">Label</option>
            <option value="annotation">Annotation</option>
          </NativeSelect>
          <Input
            aria-label="Key"
            placeholder="team"
            list={`${listID}-keys`}
            autoComplete="off"
            value={key}
            onChange={(event) => setKey(event.target.value)}
            className="w-40 font-mono"
          />
          <datalist id={`${listID}-keys`}>
            {keys.map((option) => (
              <option key={option} value={option} />
            ))}
          </datalist>
          <NativeSelect
            aria-label="Condition"
            className="w-40"
            value={condition}
            onChange={(event) => setCondition(event.target.value as Condition)}
          >
            {Object.entries(CONDITIONS).map(([option, label]) => (
              <option key={option} value={option}>
                {label}
              </option>
            ))}
          </NativeSelect>
          {condition === "is" && (
            <>
              <Input
                aria-label="Value"
                placeholder="web"
                list={`${listID}-values`}
                autoComplete="off"
                value={value}
                onChange={(event) => setValue(event.target.value)}
                className="w-40 font-mono"
              />
              <datalist id={`${listID}-values`}>
                {values.map((option) => (
                  <option key={option} value={option} />
                ))}
              </datalist>
            </>
          )}
          <Button type="submit" disabled={!key}>
            <Plus className="h-4 w-4" />
            Add Filter
          </Button>
        </form>
      )}
    </div>
  );
}
