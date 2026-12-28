import { Field } from "@/components/ui/field";
import { NativeSelect } from "@/components/ui/native-select";

const DAY = 24 * 60 * 60;

/** The value that leaves it to the server's `SNAPSHOT_DEFAULT_TTL_SECONDS`. */
export const DEFAULT_RETENTION = "";

/** The `ttlSeconds` for a chosen value; omitted when the server decides. */
export function retentionSeconds(value: string): number | undefined {
  return value === DEFAULT_RETENTION ? undefined : Number(value);
}

/** How long to keep a new snapshot, for the sandbox, VM and volume dialogs. */
export function SnapshotRetentionField({
  id,
  value,
  onChange,
  disabled,
}: {
  id: string;
  value: string;
  onChange: (value: string) => void;
  disabled?: boolean;
}) {
  return (
    <Field
      id={id}
      label="Keep for"
      hint={
        value === DEFAULT_RETENTION
          ? undefined
          : value === "0"
            ? "It stays until someone deletes it."
            : "It is deleted automatically after that."
      }
      info={
        value === DEFAULT_RETENTION
          ? "Your operator's default. If none is set, it is kept until you delete it."
          : undefined
      }
    >
      <NativeSelect
        id={id}
        value={value}
        onChange={(event) => onChange(event.target.value)}
        disabled={disabled}
      >
        <option value={DEFAULT_RETENTION}>Default</option>
        <option value={DAY}>1 day</option>
        <option value={7 * DAY}>7 days</option>
        <option value={30 * DAY}>30 days</option>
        <option value={90 * DAY}>90 days</option>
        <option value={365 * DAY}>1 year</option>
        <option value="0">Until deleted</option>
      </NativeSelect>
    </Field>
  );
}
