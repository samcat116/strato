"use client";

import { WithInfo } from "@/components/ui/info-tip";
import { Label } from "@/components/ui/label";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { useSites } from "@/lib/hooks";
import type { Site, WorkloadResourceClassReference } from "@/types/api";

export type BurstableBackend = NonNullable<Site["burstableBackends"]>[number];

const DEFAULT = "default";

function classOf(site: Site, kind: "guaranteed" | "burstable") {
  return site.resourceClasses?.find((candidate) => candidate.kind === kind);
}

/** What the selected class means for this workload, in the site's own numbers. */
function describe(site: Site | undefined, kind: "guaranteed" | "burstable") {
  const policy = site && classOf(site, "burstable");
  if (kind === "guaranteed" || !policy) {
    return "Guaranteed reserves CPU and memory 1:1. Choosing a site pins placement there.";
  }
  const memory =
    policy.memoryAllocationRatio === 1
      ? "Memory is reserved 1:1"
      : `Memory is shared at ${policy.memoryAllocationRatio}:1`;
  const brake =
    policy.memoryHighPercent < 99
      ? `, and the host slows the workload down once it uses more than ${policy.memoryHighPercent}% of it`
      : "";
  return (
    `Burstable shares each host CPU between up to ${policy.cpuAllocationRatio} vCPUs, and uses idle CPU freely. ` +
    `${memory}${brake}. ` +
    "Busy hosts take no new burstable work."
  );
}

/**
 * Picks a site's resource class. `backend` is what will run the workload, or
 * null when it cannot be burstable at all, such as an ordinary Firecracker VM.
 */
export function WorkloadResourceClassField({ value, onChange, backend, disabled }: {
  value: WorkloadResourceClassReference | null;
  onChange: (value: WorkloadResourceClassReference | null) => void;
  backend: BurstableBackend | null;
  disabled?: boolean;
}) {
  const { data: sites } = useSites();
  const options = (sites ?? []).flatMap((site) =>
    (["guaranteed", "burstable"] as const).flatMap((kind) => {
      const classID = classOf(site, kind)?.classID;
      if (!classID) return [];
      const available = kind === "guaranteed" || (backend !== null && (site.burstableBackends ?? []).includes(backend));
      return [{ site, kind, available, key: `${site.id}/${classID}`, reference: { siteID: site.id, classID } }];
    })
  );
  const selected = value && options.find((option) => option.key === `${value.siteID}/${value.classID}`);

  return (
    <div className="space-y-2">
      <WithInfo
        label="Resource class"
        info={describe(selected?.site, selected?.kind ?? "guaranteed")}
      >
        <Label htmlFor="workload-resource-class">Resource class</Label>
      </WithInfo>
      <Select
        value={value ? `${value.siteID}/${value.classID}` : DEFAULT}
        onValueChange={(key) => onChange(options.find((option) => option.key === key)?.reference ?? null)}
        disabled={disabled}
      >
        <SelectTrigger
          id="workload-resource-class"
          className="w-full"
          aria-describedby={selected && !selected.available ? "workload-resource-class-help" : undefined}
        >
          <SelectValue />
        </SelectTrigger>
        <SelectContent>
          <SelectItem value={DEFAULT}>Guaranteed · any site</SelectItem>
          {options.map((option) => (
            <SelectItem key={option.key} value={option.key} disabled={!option.available}>
              {option.kind === "guaranteed" ? "Guaranteed" : "Burstable"} · {option.site.name}
              {option.available ? "" : " (unavailable)"}
            </SelectItem>
          ))}
        </SelectContent>
      </Select>
      {selected && !selected.available && (
        <p id="workload-resource-class-help" className="text-xs text-destructive">
          {backend === null
            ? "Burstable needs a QEMU VM. Choose QEMU or a guaranteed class."
            : `No online host in ${selected.site.name} can run this as burstable right now.`}
        </p>
      )}
    </div>
  );
}
