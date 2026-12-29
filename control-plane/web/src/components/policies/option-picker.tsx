"use client";

import { useId, useRef, useState } from "react";

import { Input } from "@/components/ui/input";
import { cn } from "@/lib/utils";

export interface PickerOption {
  key: string;
  label: string;
  /** Beside the label: the kind of thing it is, or what it covers. */
  detail?: string;
  /** Options of one group follow each other under its heading. */
  group: string;
}

/** A search field that adds one option at a time to the list above it. */
export function OptionPicker({
  id,
  label,
  placeholder,
  options,
  onPick,
  onEnterText,
  textHint,
}: {
  id: string;
  /** Names the field for assistive technology. */
  label: string;
  placeholder: string;
  options: PickerOption[];
  onPick: (key: string) => void;
  /** Takes text that no option matches, such as an email address. */
  onEnterText?: (text: string) => void;
  /** What the entry for that text says, such as "Find". */
  textHint?: string;
}) {
  const listId = useId();
  const list = useRef<HTMLUListElement>(null);
  const [query, setQuery] = useState("");
  const [open, setOpen] = useState(false);
  const [active, setActive] = useState(0);

  const text = query.trim();
  const words = text.toLowerCase().split(/\s+/).filter(Boolean);
  const matches = options.filter((option) => {
    const text = `${option.label} ${option.detail ?? ""} ${option.key}`.toLowerCase();
    return words.every((word) => text.includes(word));
  });
  // Typing a whole name, such as "viewer", means that one.
  const exact = (option: PickerOption) =>
    [option.label, option.key].some((name) => name.toLowerCase() === text.toLowerCase());
  matches.sort((a, b) => Number(exact(b)) - Number(exact(a)));
  const offersText = !!onEnterText && text.length > 0;
  const count = matches.length + (offersText ? 1 : 0);
  const current = Math.min(active, Math.max(0, count - 1));

  const choose = (index: number) => {
    const option = matches[index];
    if (option) onPick(option.key);
    else if (offersText) onEnterText(text);
    else return;
    setQuery("");
    setActive(0);
    setOpen(false);
  };

  const move = (index: number) => {
    setActive(index);
    list.current
      ?.querySelector(`[data-index="${index}"]`)
      ?.scrollIntoView?.({ block: "nearest" });
  };

  const entry = (index: number, title: string, detail?: string) => (
    <li
      key={index}
      id={`${listId}-${index}`}
      data-index={index}
      role="option"
      aria-selected={index === current}
      // Keeps the focus in the field, so the list doesn't close first.
      onMouseDown={(event) => event.preventDefault()}
      onClick={() => choose(index)}
      onMouseMove={() => setActive(index)}
      className={cn(
        "flex cursor-pointer items-baseline justify-between gap-3 rounded-sm px-2 py-1.5 text-sm",
        index === current && "bg-accent text-accent-foreground"
      )}
    >
      <span className="min-w-0 truncate">{title}</span>
      {detail && (
        <span className="shrink-0 text-xs text-muted-foreground">{detail}</span>
      )}
    </li>
  );

  return (
    <div className="relative">
      <Input
        id={id}
        role="combobox"
        aria-label={label}
        aria-expanded={open}
        aria-controls={listId}
        aria-autocomplete="list"
        aria-activedescendant={open && count > 0 ? `${listId}-${current}` : undefined}
        autoComplete="off"
        placeholder={placeholder}
        value={query}
        onChange={(event) => {
          setQuery(event.target.value);
          setActive(0);
          setOpen(true);
        }}
        onFocus={() => setOpen(true)}
        onClick={() => setOpen(true)}
        onBlur={() => setOpen(false)}
        onKeyDown={(event) => {
          if (event.key === "ArrowDown" || event.key === "ArrowUp") {
            event.preventDefault();
            if (!open) setOpen(true);
            else if (count > 0) {
              move((current + (event.key === "ArrowDown" ? 1 : count - 1)) % count);
            }
          } else if (event.key === "Enter") {
            // Never submits the form: the choice comes first.
            event.preventDefault();
            if (open) choose(current);
          } else if (event.key === "Escape" && open) {
            event.stopPropagation();
            setOpen(false);
          }
        }}
      />
      {open && (
        <ul
          ref={list}
          id={listId}
          role="listbox"
          aria-label={label}
          className="absolute z-50 mt-1 max-h-72 w-full overflow-y-auto rounded-md border bg-popover p-1 text-popover-foreground shadow-md"
        >
          {matches.map((option, index) => [
            option.group !== matches[index - 1]?.group && (
              <li
                key={`group-${option.group}`}
                role="presentation"
                className="px-2 pt-2 pb-1 text-xs font-medium text-muted-foreground"
              >
                {option.group}
              </li>
            ),
            entry(index, option.label, option.detail),
          ])}
          {offersText && entry(matches.length, `${textHint ?? "Use"} "${text}"`)}
          {count === 0 && (
            <li role="presentation" className="px-2 py-1.5 text-sm text-muted-foreground">
              Nothing matches.
            </li>
          )}
        </ul>
      )}
    </div>
  );
}
