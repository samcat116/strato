"use client";

import { useState } from "react";

import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import {
  floatingIPsApi,
  type FloatingIP,
  type FloatingIPPool,
} from "@/lib/api/platform-services";
import type { Site, VM } from "@/types/api";

interface DialogProps {
  onClose: () => void;
  onSaved: () => void;
}

/** Allocates an address from a pool to a project. */
export function AllocateFloatingIPDialog({
  pools,
  projectId,
  projectName,
  onClose,
  onSaved,
}: DialogProps & {
  pools: FloatingIPPool[];
  projectId: string;
  projectName: string;
}) {
  const [poolId, setPoolId] = useState(pools.length === 1 ? pools[0].id : "");

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="Allocate Floating IP"
      description={`Reserve a public address for ${projectName}.`}
      submitLabel="Allocate Floating IP"
      pendingLabel="Allocating…"
      disabled={!poolId}
      onSubmit={async () => {
        await floatingIPsApi.allocate({ poolId, projectId });
        onSaved();
      }}
      successMessage="Floating IP allocated"
      errorFallback="Failed to allocate floating IP"
    >
      <Field
        id="allocation-pool"
        label="Address pool"
        hint={
          pools.length === 0
            ? "There are no address pools yet. An organization administrator can create one."
            : "The address can only be used by VMs at the pool's site."
        }
      >
        <NativeSelect
          id="allocation-pool"
          value={poolId}
          onChange={(event) => setPoolId(event.target.value)}
          required
        >
          <option value="">Select a pool</option>
          {pools.map((pool) => (
            <option key={pool.id} value={pool.id}>
              {pool.name} ({pool.cidr})
            </option>
          ))}
        </NativeSelect>
      </Field>
    </FormDialog>
  );
}

/** Attaches an address to one of a VM's interfaces. */
export function AttachFloatingIPDialog({
  address,
  vms,
  onClose,
  onSaved,
}: DialogProps & { address: FloatingIP; vms: VM[] }) {
  const [vmId, setVMId] = useState("");
  const [interfaceId, setInterfaceId] = useState("");
  const vm = vms.find((candidate) => candidate.id === vmId);
  const interfaces = (vm?.networkInterfaces ?? []).filter((nic) => nic.id);

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="Attach Floating IP"
      description={`Send traffic for ${address.address} to a VM.`}
      submitLabel="Attach"
      pendingLabel="Attaching…"
      disabled={!vmId}
      onSubmit={async () => {
        await floatingIPsApi.attach(address.id, vmId, interfaceId || undefined);
        onSaved();
      }}
      successMessage={`${address.address} attached`}
      errorFallback="Failed to attach floating IP"
    >
      <Field id="attach-vm" label="Virtual machine">
        <NativeSelect
          id="attach-vm"
          value={vmId}
          onChange={(event) => {
            setVMId(event.target.value);
            setInterfaceId("");
          }}
          required
        >
          <option value="">Select a VM</option>
          {vms.map((candidate) => (
            <option key={candidate.id} value={candidate.id}>
              {candidate.name}
            </option>
          ))}
        </NativeSelect>
      </Field>
      {interfaces.length > 1 && (
        <Field id="attach-interface" label="Interface">
          <NativeSelect
            id="attach-interface"
            value={interfaceId}
            onChange={(event) => setInterfaceId(event.target.value)}
          >
            <option value="">First interface</option>
            {interfaces.map((nic) => (
              <option key={nic.id} value={nic.id}>
                {nic.deviceName} ({nic.network ?? nic.networkId})
              </option>
            ))}
          </NativeSelect>
        </Field>
      )}
    </FormDialog>
  );
}

/** Creates an address pool or edits an existing one. */
export function FloatingIPPoolDialog({
  pool,
  sites,
  organizationId,
  onClose,
  onSaved,
}: DialogProps & {
  pool?: FloatingIPPool;
  sites: Site[];
  organizationId: string;
}) {
  const [name, setName] = useState(pool?.name ?? "");
  const [cidr, setCIDR] = useState(pool?.cidr ?? "");
  const [gateway, setGateway] = useState(pool?.gateway ?? "");
  const [siteId, setSiteId] = useState(pool?.siteId ?? "");

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={pool ? "Edit Address Pool" : "Create Address Pool"}
      description={
        pool
          ? `Change where ${pool.name} is served and which address is its gateway.`
          : "A range of public addresses that one site answers for."
      }
      submitLabel={pool ? "Save Changes" : "Create Address Pool"}
      pendingLabel={pool ? "Saving…" : "Creating…"}
      disabled={!siteId || (!pool && (!name.trim() || !cidr.trim()))}
      onSubmit={async () => {
        const trimmedGateway = gateway.trim() || undefined;
        if (pool) {
          // A full replacement: leaving the gateway out removes it.
          await floatingIPsApi.updatePool(pool.id, {
            siteId,
            gateway: trimmedGateway,
          });
        } else {
          await floatingIPsApi.createPool({
            name: name.trim(),
            cidr: cidr.trim(),
            gateway: trimmedGateway,
            siteId,
            organizationId,
          });
        }
        onSaved();
      }}
      successMessage={pool ? "Address pool updated" : "Address pool created"}
      errorFallback="Failed to save address pool"
    >
      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="pool-name" label="Name">
          <Input
            id="pool-name"
            value={name}
            onChange={(event) => setName(event.target.value)}
            placeholder="public"
            maxLength={128}
            disabled={!!pool}
            required
          />
        </Field>
        <Field id="pool-cidr" label="CIDR">
          <Input
            id="pool-cidr"
            className="font-mono"
            value={cidr}
            onChange={(event) => setCIDR(event.target.value)}
            placeholder="203.0.113.0/24"
            disabled={!!pool}
            required
          />
        </Field>
      </div>
      <Field
        id="pool-gateway"
        label="Gateway (optional)"
        hint="Never allocated to a project."
      >
        <Input
          id="pool-gateway"
          className="font-mono"
          value={gateway}
          onChange={(event) => setGateway(event.target.value)}
          placeholder="203.0.113.1"
        />
      </Field>
      <Field id="pool-site" label="Site">
        <NativeSelect
          id="pool-site"
          value={siteId}
          onChange={(event) => setSiteId(event.target.value)}
          required
        >
          <option value="">Select a site</option>
          {pool && !sites.some((site) => site.id === pool.siteId) && (
            <option value={pool.siteId}>Current site</option>
          )}
          {sites.map((site) => (
            <option key={site.id} value={site.id}>
              {site.name}
            </option>
          ))}
        </NativeSelect>
      </Field>
    </FormDialog>
  );
}
