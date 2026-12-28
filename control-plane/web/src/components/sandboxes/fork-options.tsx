"use client";

import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { NativeSelect } from "@/components/ui/native-select";
import { WorkloadResourceClassField } from "@/components/ui/workload-resource-class-field";
import { useNetworks } from "@/lib/hooks/use-networks";
import { useSecurityGroups } from "@/lib/hooks/use-security-groups";
import { useProjectContext } from "@/providers";
import { parseEnv } from "@/lib/env-lines";
import {
  MAX_SECURITY_GROUPS_PER_NIC,
  type Sandbox,
  type ForkSandboxSnapshotRequest,
} from "@/types/api";

export type ForkOptions = Pick<
  ForkSandboxSnapshotRequest,
  "environment" | "networkId" | "projectId" | "resourceClass" | "securityGroupIds" | "ttlSeconds"
> & {
  overrides?: { name?: string; variables?: string }[];
};

export function forkPayload(
  { overrides, ...options }: ForkOptions,
  count: number
): ForkSandboxSnapshotRequest {
  const forks = Array.from({ length: count }, (_, index) => {
    const item = overrides?.[index];
    const env = parseEnv(item?.variables ?? "");
    return {
      name: item?.name?.trim() || undefined,
      env: Object.keys(env).length ? env : undefined,
    };
  });
  return { ...options, ...(forks.some((item) => item.name || item.env) ? { forks } : { count }) };
}

export function ForkFields({
  sandbox,
  options,
  setOptions,
  count,
}: {
  sandbox: Sandbox;
  options: ForkOptions;
  setOptions: (options: ForkOptions) => void;
  count: number;
}) {
  const { projects } = useProjectContext();
  const projectId = options.projectId ?? sandbox.projectId;
  const project = projects.find((p) => p.id === projectId);
  const networked = !!sandbox.networkInterfaces?.length;
  const networks = useNetworks(networked ? projectId : undefined);
  const groups = useSecurityGroups(networked ? projectId : undefined);
  const selected = options.securityGroupIds ?? [];
  const update = (fields: Partial<ForkOptions>) => setOptions({ ...options, ...fields });
  return (
    <div className="space-y-4">
      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="fork-project" label="Destination project">
          <NativeSelect
            id="fork-project"
            value={options.projectId ?? ""}
            onChange={(event) =>
              update({
                projectId: event.target.value || undefined,
                environment: undefined,
                networkId: undefined,
                securityGroupIds: undefined,
                resourceClass: undefined,
              })
            }
          >
            <option value="">Source project</option>
            {projects
              .filter((p) => p.id !== sandbox.projectId)
              .map((p) => (
                <option key={p.id} value={p.id}>
                  {p.name}
                </option>
              ))}
          </NativeSelect>
        </Field>
        <Field id="fork-environment" label="Project environment">
          <NativeSelect
            id="fork-environment"
            value={options.environment ?? ""}
            onChange={(event) => update({ environment: event.target.value || undefined })}
          >
            <option value="">{options.projectId ? "Project default" : "Same as source"}</option>
            {project?.environments.map((env) => (
              <option key={env} value={env}>
                {env}
              </option>
            ))}
          </NativeSelect>
        </Field>
        <Field id="fork-ttl" label="Idle TTL (seconds)">
          <Input
            id="fork-ttl"
            type="number"
            min={1}
            value={options.ttlSeconds ?? ""}
            onChange={(event) =>
              update({ ttlSeconds: event.target.value ? Number(event.target.value) : undefined })
            }
          />
        </Field>
        {networked && (
          <Field
            id="fork-network"
            label="Network"
            error={networks.isError ? "Could not load networks" : null}
          >
            <NativeSelect
              id="fork-network"
              value={options.networkId ?? ""}
              required={!!options.projectId}
              onChange={(event) => update({ networkId: event.target.value || undefined })}
            >
              <option value="">{options.projectId ? "Select a network" : "Source network"}</option>
              {networks.data
                ?.filter((n) => n.id)
                .map((n) => (
                  <option key={n.id} value={n.id}>
                    {n.name}
                  </option>
                ))}
            </NativeSelect>
          </Field>
        )}
      </div>
      {networked && (
        <fieldset className="space-y-2 text-sm">
          <legend>Security groups</legend>
          <p className="text-xs text-muted-foreground">
            Leave blank to use{" "}
            {options.projectId ? "the destination’s default group" : "the source groups"}.
          </p>
          {groups.isError && <p role="alert">Could not load groups</p>}
          {groups.data?.map((group) => (
            <label key={group.id} className="flex items-center gap-2">
              <input
                type="checkbox"
                checked={selected.includes(group.id)}
                disabled={
                  !selected.includes(group.id) && selected.length >= MAX_SECURITY_GROUPS_PER_NIC
                }
                onChange={(e) => {
                  const ids = e.target.checked
                    ? [...selected, group.id]
                    : selected.filter((id) => id !== group.id);
                  update({ securityGroupIds: ids.length ? ids : undefined });
                }}
              />
              {group.name}
            </label>
          ))}
        </fieldset>
      )}
      <WorkloadResourceClassField
        value={options.resourceClass ?? null}
        onChange={(value) => update({ resourceClass: value ?? undefined })}
        backend="jailedFirecrackerSandbox"
      />
      {count > 0 && (
        <details className="space-y-3 text-sm">
          <summary className="cursor-pointer">Customize individual copies</summary>
          {Array.from({ length: count }, (_, index) => {
            const item = options.overrides?.[index];
            function change(fields: { name?: string; variables?: string }) {
              const overrides = [...(options.overrides ?? [])];
              overrides[index] = { ...item, ...fields };
              update({ overrides });
            }
            return (
              <div key={index} className="grid gap-3 sm:grid-cols-2">
                <Field id={"copy-name-" + index} label={"Copy " + (index + 1) + " name"}>
                  <Input
                    id={"copy-name-" + index}
                    value={item?.name ?? ""}
                    placeholder="Automatic"
                    onChange={(e) => change({ name: e.target.value })}
                  />
                </Field>
                <Field id={"copy-vars-" + index} label={"Copy " + (index + 1) + " variables"}>
                  <Textarea
                    id={"copy-vars-" + index}
                    value={item?.variables ?? ""}
                    placeholder="KEY=value"
                    onChange={(e) => change({ variables: e.target.value })}
                  />
                </Field>
              </div>
            );
          })}
        </details>
      )}
    </div>
  );
}
