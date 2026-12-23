import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import type { SetVolumeIOLimitsRequest, VolumeIOLimits } from "@/types/api";

const MIB = 1024 ** 2;

/** I/O limits as typed: blank means no limit. */
export interface VolumeIOLimitsDraft {
  iops: string;
  /** In MiB/s, where the API takes bytes per second. */
  throughput: string;
}

export const NO_IO_LIMITS: VolumeIOLimitsDraft = { iops: "", throughput: "" };

export function ioLimitsDraft({
  iopsTotal,
  bpsTotal,
}: VolumeIOLimits = {}): VolumeIOLimitsDraft {
  return {
    iops: iopsTotal ? String(iopsTotal) : "",
    throughput: bpsTotal ? String(bpsTotal / MIB) : "",
  };
}

/** The limits as the API takes them, leaving out any that is blank. */
export function ioLimitsFromDraft(
  draft: VolumeIOLimitsDraft
): SetVolumeIOLimitsRequest {
  return {
    ...(draft.iops ? { iopsTotal: Number(draft.iops) } : {}),
    ...(draft.throughput
      ? { bpsTotal: Math.round(Number(draft.throughput) * MIB) }
      : {}),
  };
}

/** The two fields that cap a volume's reads and writes combined. */
export function VolumeIOLimitFields({
  value,
  onChange,
  autoFocus,
}: {
  value: VolumeIOLimitsDraft;
  onChange: (value: VolumeIOLimitsDraft) => void;
  autoFocus?: boolean;
}) {
  return (
    <>
      <Field id="io-limit-iops" label="Operations per second">
        <Input
          id="io-limit-iops"
          type="number"
          min={1}
          value={value.iops}
          onChange={(event) => onChange({ ...value, iops: event.target.value })}
          placeholder="No limit"
          autoFocus={autoFocus}
        />
      </Field>
      <Field id="io-limit-throughput" label="Throughput (MiB/s)">
        <Input
          id="io-limit-throughput"
          type="number"
          step="any"
          // The API's minimum of one byte, so a tiny cap set elsewhere
          // doesn't block editing the other field.
          min={1 / MIB}
          value={value.throughput}
          onChange={(event) =>
            onChange({ ...value, throughput: event.target.value })
          }
          placeholder="No limit"
        />
      </Field>
    </>
  );
}
