"use client";

import { useState } from "react";

import { MetadataFields, projectNode, useMetadataDraft } from "@/components/metadata";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { WithInfo } from "@/components/ui/info-tip";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { NativeSelect } from "@/components/ui/native-select";
import { Switch } from "@/components/ui/switch";
import {
  loadBalancersApi,
  type LoadBalancer,
  type LoadBalancerHealthCheck,
} from "@/lib/api/platform-services";
import { changedFields } from "@/lib/changed-fields";
import type { Network } from "@/types/api";

// Matches LoadBalancerHealthCheckConfig.disabled in the control plane.
const DEFAULT_HEALTH_CHECK: LoadBalancerHealthCheck = {
  enabled: false,
  intervalSeconds: 5,
  timeoutSeconds: 2,
  successThreshold: 1,
  failureThreshold: 3,
};

const HEALTH_FIELDS = [
  { key: "intervalSeconds", label: "Interval (seconds)", max: 300 },
  { key: "timeoutSeconds", label: "Timeout (seconds)", max: 60 },
  { key: "successThreshold", label: "Healthy after (checks)", max: 10 },
  { key: "failureThreshold", label: "Unhealthy after (checks)", max: 10 },
] as const;

interface LoadBalancerFormDialogProps {
  /** The load balancer to edit; omit to create one. */
  loadBalancer?: LoadBalancer;
  projectId: string;
  projectName: string;
  networks: Network[];
  onClose: () => void;
  onSaved: () => void;
}

/** Creates a load balancer or edits an existing one. */
export function LoadBalancerFormDialog({
  loadBalancer,
  projectId,
  projectName,
  networks,
  onClose,
  onSaved,
}: LoadBalancerFormDialogProps) {
  const [initial] = useState({
    name: loadBalancer?.name ?? "",
    protocol: loadBalancer?.protocol ?? "tcp",
    healthCheck: loadBalancer?.healthCheck ?? DEFAULT_HEALTH_CHECK,
  });
  const [name, setName] = useState(initial.name);
  const [networkId, setNetworkId] = useState(
    loadBalancer?.logicalNetworkId ?? ""
  );
  const [protocol, setProtocol] = useState(initial.protocol);
  const [healthCheck, setHealthCheck] = useState(initial.healthCheck);
  const metadata = useMetadataDraft();

  const timeoutTooLong =
    healthCheck.timeoutSeconds > healthCheck.intervalSeconds;

  const save = async () => {
    const trimmedName = name.trim();
    if (loadBalancer) {
      await loadBalancersApi.update(
        loadBalancer.id,
        changedFields(initial, { name: trimmedName, protocol, healthCheck })
      );
    } else {
      await loadBalancersApi.create({
        name: trimmedName,
        projectId,
        logicalNetworkId: networkId,
        protocol,
        healthCheck,
        ...metadata.changes(),
      });
    }
    onSaved();
  };

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={loadBalancer ? "Edit Load Balancer" : "Create Load Balancer"}
      description={
        loadBalancer
          ? `Its address stays ${loadBalancer.vip}.`
          : `Create a load balancer in ${projectName}.`
      }
      info={
        loadBalancer ? undefined : "Add listeners and backends afterwards."
      }
      submitLabel={loadBalancer ? "Save Changes" : "Create Load Balancer"}
      pendingLabel={loadBalancer ? "Saving…" : "Creating…"}
      disabled={!name.trim() || !networkId || timeoutTooLong}
      onSubmit={save}
      successMessage={
        loadBalancer
          ? `Load balancer "${name.trim()}" updated`
          : `Load balancer "${name.trim()}" created`
      }
      errorFallback="Failed to save load balancer"
    >
      <Field id="lb-name" label="Name">
        <Input
          id="lb-name"
          value={name}
          onChange={(event) => setName(event.target.value)}
          placeholder="web"
          maxLength={128}
          required
          autoFocus
        />
      </Field>
      <div className="grid gap-4 sm:grid-cols-2">
        <Field
          id="lb-network"
          label="Network"
          hint={loadBalancer ? "Can't be changed after creation." : undefined}
          info="The virtual IP is allocated from this network, which needs an IPv4 subnet."
        >
          <NativeSelect
            id="lb-network"
            value={networkId}
            onChange={(event) => setNetworkId(event.target.value)}
            disabled={!!loadBalancer}
            required
          >
            <option value="">Select a network</option>
            {networks.map((network) => (
              <option key={network.id} value={network.id} disabled={!network.subnet}>
                {network.name}
                {network.subnet ? "" : " (no IPv4 subnet)"}
              </option>
            ))}
          </NativeSelect>
        </Field>
        <Field id="lb-protocol" label="Protocol">
          <NativeSelect
            id="lb-protocol"
            value={protocol}
            onChange={(event) =>
              setProtocol(event.target.value as LoadBalancer["protocol"])
            }
          >
            <option value="tcp">TCP</option>
            <option value="udp">UDP</option>
          </NativeSelect>
        </Field>
      </div>

      <div className="space-y-4 rounded-lg border p-4">
        <div className="flex items-center justify-between gap-4">
          <WithInfo
            label="Health checks"
            info="Stop sending traffic to backends that don't respond."
          >
            <Label htmlFor="lb-health">Health checks</Label>
          </WithInfo>
          <Switch
            id="lb-health"
            checked={healthCheck.enabled}
            onClick={() =>
              setHealthCheck((current) => ({
                ...current,
                enabled: !current.enabled,
              }))
            }
          />
        </div>
        {healthCheck.enabled && (
          <div className="grid gap-4 sm:grid-cols-2">
            {HEALTH_FIELDS.map((field) => (
              <Field key={field.key} id={`lb-${field.key}`} label={field.label}>
                <Input
                  id={`lb-${field.key}`}
                  type="number"
                  min={1}
                  max={field.max}
                  value={healthCheck[field.key] || ""}
                  onChange={(event) =>
                    setHealthCheck((current) => ({
                      ...current,
                      [field.key]: Number(event.target.value),
                    }))
                  }
                  required
                />
              </Field>
            ))}
          </div>
        )}
        {timeoutTooLong && (
          <p role="alert" className="text-xs text-destructive">
            The timeout can&apos;t be longer than the interval.
          </p>
        )}
      </div>
      {!loadBalancer && (
        <MetadataFields draft={metadata} node={projectNode(projectId)} />
      )}
    </FormDialog>
  );
}
