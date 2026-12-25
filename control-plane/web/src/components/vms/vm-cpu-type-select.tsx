"use client";

import { NativeSelect } from "@/components/ui/native-select";
import { useVMCPUTypes } from "@/lib/hooks/use-vms";

export const HOST_CPU_TYPE = "host";

/** Whether a type is a level such as `x86-64-v3`, rather than a CPU model. */
export function isPortableCPUType(type: string): boolean {
  return type.startsWith("x86-64-v");
}

/** A CPU type as people read it. Levels and models keep their own names. */
export function cpuTypeLabel(type: string): string {
  return type === HOST_CPU_TYPE ? "Same as host" : type;
}

/** What a CPU type means for moving the VM. */
export function cpuTypeHint(type: string): string {
  return type === HOST_CPU_TYPE
    ? "Every feature of the host's CPU. The VM can only move live to an identical one."
    : "The VM can move live between different CPUs from the same vendor.";
}

interface VMCPUTypeSelectProps {
  id: string;
  projectId?: string;
  /** Empty for the default, where `allowDefault` offers it. */
  value: string;
  onValueChange: (value: string) => void;
  allowDefault?: boolean;
  disabled?: boolean;
}

/** Lists the CPU types that some host of the project can run. */
export function VMCPUTypeSelect({
  id,
  projectId,
  value,
  onValueChange,
  allowDefault = false,
  disabled,
}: VMCPUTypeSelectProps) {
  const { data } = useVMCPUTypes(projectId);
  // The current type stays listed even when no host offers it any more.
  const types = [
    ...new Set([HOST_CPU_TYPE, ...(data?.types ?? []), ...(value ? [value] : [])]),
  ];
  const levels = types.filter(isPortableCPUType);
  const models = types.filter(
    (type) => type !== HOST_CPU_TYPE && !isPortableCPUType(type)
  );

  return (
    <NativeSelect
      id={id}
      value={value}
      onChange={(event) => onValueChange(event.target.value)}
      disabled={disabled}
    >
      {allowDefault && (
        <option value="">
          {data ? `Default (${cpuTypeLabel(data.default)})` : "Default"}
        </option>
      )}
      <option value={HOST_CPU_TYPE}>{cpuTypeLabel(HOST_CPU_TYPE)}</option>
      {levels.length > 0 && (
        <optgroup label="Portable">
          {levels.map((type) => (
            <option key={type} value={type}>
              {type}
            </option>
          ))}
        </optgroup>
      )}
      {models.length > 0 && (
        <optgroup label="CPU models">
          {models.map((type) => (
            <option key={type} value={type}>
              {type}
            </option>
          ))}
        </optgroup>
      )}
    </NativeSelect>
  );
}
