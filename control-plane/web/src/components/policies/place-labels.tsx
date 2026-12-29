import { useId, useState } from "react";
import { Tag } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { useLabelKeys } from "@/lib/hooks/use-label-keys";
import { formatLabel, type LabelTerm } from "@/lib/metadata";
import { type Named } from "./policy-model";
import { Chip } from "./policy-parts";

/** Which resources at a place a policy means, by their own labels. */
export function PlaceLabels<Item extends Named>({
  place,
  organizationId,
  readOnly,
  onChange,
}: {
  place: Item;
  organizationId?: string;
  readOnly: boolean;
  onChange: (place: Item) => void;
}) {
  const [isAdding, setAdding] = useState(false);
  const labels = place.labels ?? [];
  const sameLabels = place.sameLabels ?? [];
  const name = place.name ?? place.id;
  const without = <Value,>(list: Value[], item: Value) => list.filter((other) => other !== item);

  return (
    <div className="space-y-2 border-l pl-3">
      {labels.length + sameLabels.length > 0 && (
        <ul className="flex flex-wrap items-center gap-2" aria-label={`Labels needed in ${name}`}>
          {labels.map((label) => (
            <Chip
              key={formatLabel(label)}
              label={formatLabel(label)}
              detail={label.value === undefined ? "Any value" : "Label"}
              onRemove={() => onChange({ ...place, labels: without(labels, label) })}
            />
          ))}
          {sameLabels.map((key) => (
            <Chip
              key={key}
              label={`Same ${key}`}
              detail="As who asks"
              onRemove={() => onChange({ ...place, sameLabels: without(sameLabels, key) })}
            />
          ))}
        </ul>
      )}
      {isAdding ? (
        <LabelForm
          place={name}
          organizationId={organizationId}
          onCancel={() => setAdding(false)}
          onAdd={(label, isSame) => {
            setAdding(false);
            onChange(
              isSame
                ? { ...place, sameLabels: [...without(sameLabels, label.key), label.key] }
                : { ...place, labels: [...labels.filter(({ key }) => key !== label.key), label] }
            );
          }}
        />
      ) : (
        !readOnly && (
          <Button
            type="button"
            variant="ghost"
            size="sm"
            aria-label={`Only what has a label in ${name}`}
            onClick={() => setAdding(true)}
          >
            <Tag /> {labels.length + sameLabels.length > 0 ? "And a Label" : "Only With a Label"}
          </Button>
        )
      )}
    </div>
  );
}

function LabelForm({
  place,
  organizationId,
  onAdd,
  onCancel,
}: {
  place: string;
  organizationId?: string;
  onAdd: (label: LabelTerm, isSame: boolean) => void;
  onCancel: () => void;
}) {
  const listId = useId();
  const suggestions = useLabelKeys(
    organizationId ? { type: "organization", id: organizationId } : undefined
  );
  const [isSame, setSame] = useState(false);
  const [key, setKey] = useState("");
  const [value, setValue] = useState("");
  const values = suggestions.find((suggestion) => suggestion.key === key)?.values ?? [];
  const add = () => {
    if (key) onAdd({ key, ...(value && { value }) }, isSame);
  };
  // Enter adds the label and doesn't save the policy.
  const onKeyDown = (event: React.KeyboardEvent) => {
    if (event.key !== "Enter") return;
    event.preventDefault();
    add();
  };
  return (
    <div role="group" aria-label={`Label in ${place}`} className="flex flex-wrap items-center gap-2">
      <NativeSelect
        aria-label="Kind of label"
        className="w-auto"
        value={isSame ? "same" : "label"}
        onChange={(event) => setSame(event.target.value === "same")}
      >
        <option value="label">Has the label</option>
        <option value="same">Has the same label as who asks</option>
      </NativeSelect>
      <Input
        aria-label="Label key"
        placeholder="team"
        className="w-32 font-mono"
        autoFocus
        autoComplete="off"
        list={`${listId}-keys`}
        value={key}
        onChange={(event) => setKey(event.target.value)}
        onKeyDown={onKeyDown}
      />
      <datalist id={`${listId}-keys`}>
        {suggestions.map((suggestion) => (
          <option key={suggestion.key} value={suggestion.key} />
        ))}
      </datalist>
      {!isSame && (
        <>
          <Input
            aria-label="Label value"
            placeholder="Any value"
            className="w-32 font-mono"
            autoComplete="off"
            list={`${listId}-values`}
            value={value}
            onChange={(event) => setValue(event.target.value)}
            onKeyDown={onKeyDown}
          />
          <datalist id={`${listId}-values`}>
            {values.map((known) => (
              <option key={known} value={known} />
            ))}
          </datalist>
        </>
      )}
      <Button type="button" variant="outline" size="sm" disabled={!key} onClick={add}>
        Add Label
      </Button>
      <Button type="button" variant="ghost" size="sm" onClick={onCancel}>
        Cancel
      </Button>
    </div>
  );
}
