import { CheckboxField } from "@/components/ui/checkbox-field";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import type { VM, Volume } from "@/types/api";

/** How the VM sees an attached volume, as typed. */
export interface VolumeAttachmentDraft {
  /** Blank leaves the volume out of the boot order. */
  bootOrder: string;
  readOnly: boolean;
}

export const DEFAULT_ATTACHMENT: VolumeAttachmentDraft = {
  bootOrder: "",
  readOnly: false,
};

/** The options as the API takes them. */
export function attachmentOptions({ bootOrder, readOnly }: VolumeAttachmentDraft) {
  return {
    bootOrder: bootOrder.trim() === "" ? undefined : Number(bootOrder),
    readonly: readOnly || undefined,
  };
}

/**
 * Whether the volume and VM share an environment. The API refuses to attach
 * across environments, because each has quotas of its own.
 */
export function sharesEnvironment(
  volume: Pick<Volume, "environment">,
  vm: Pick<VM, "environment">
): boolean {
  // An older control plane doesn't say, and still checks.
  if (!volume.environment || !vm.environment) return true;
  return volume.environment === vm.environment;
}

/** Whether the API refused an attachment because of its boot order. */
export function isBootOrderError(message: string): boolean {
  return /boot ?order/i.test(message);
}

/** The boot order and read-only options of an Attach Volume dialog. */
export function VolumeAttachmentFields({
  value,
  onChange,
  bootOrderError,
}: {
  value: VolumeAttachmentDraft;
  onChange: (value: VolumeAttachmentDraft) => void;
  /** Why the API refused the boot order last submitted. */
  bootOrderError: string | null;
}) {
  return (
    <>
      <Field
        id="attach-boot-order"
        label="Boot order (optional)"
        hint="Lower numbers boot first, and each VM can use a number once. The system disk has 0."
        error={bootOrderError}
      >
        <Input
          id="attach-boot-order"
          type="number"
          min={0}
          step={1}
          placeholder="Not a boot disk"
          value={value.bootOrder}
          onChange={(event) =>
            onChange({ ...value, bootOrder: event.target.value })
          }
          aria-invalid={bootOrderError !== null}
          aria-describedby={
            bootOrderError !== null ? "attach-boot-order-error" : undefined
          }
        />
      </Field>
      <CheckboxField
        id="attach-read-only"
        label="Read-only"
        hint="The VM can read the volume but not write to it."
        checked={value.readOnly}
        onCheckedChange={(readOnly) => onChange({ ...value, readOnly })}
      />
    </>
  );
}
