"use client";

import { useState } from "react";
import { CheckboxField } from "@/components/ui/checkbox-field";
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { DialogForm } from "@/components/ui/dialog-form";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { errorMessage } from "@/lib/errors";
import { networksApi } from "@/lib/api/networks";
import { changedFields } from "@/lib/changed-fields";
import type { Network } from "@/types/api";
import { toast } from "sonner";
import { Ipv4Fields, emptyIpv4Form, ipv4FormError, parseIpv4Form } from "./ipv4-fields";
import {
  NetworkServicesFields,
  parseDhcpForm,
  type DhcpFormState,
} from "./network-services-fields";

interface EditNetworkDialogProps {
  network: Network | null;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onUpdated?: () => void;
}

function dhcpFormFrom(network: Network): DhcpFormState {
  return {
    dhcpEnabled: network.dhcpEnabled,
    dnsServers: network.dnsServers.join(", "),
    domainName: network.domainName ?? "",
    leaseTime: network.leaseTime != null ? String(network.leaseTime) : "",
  };
}

/**
 * Edits a network's gateway and DHCP/DNS configuration, and adds the address
 * family it doesn't have. Existing subnets and the name are intentionally left
 * to the create flow / server constraints; changing these settings re-syncs the
 * config to agents, which running guests pick up on their next DHCP renew. Guests on a static network don't: cloud-init applies the
 * network's DNS once at VM creation, so an edit there only reaches new VMs.
 */
export function EditNetworkDialog({
  network,
  open,
  onOpenChange,
  onUpdated,
}: EditNetworkDialogProps) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent size="xl" aria-describedby={undefined}>
        {network && (
          // Keyed on the network id so switching targets remounts the form with
          // fresh initial state — no effect needed to re-seed.
          <EditNetworkForm
            key={network.id}
            network={network}
            onOpenChange={onOpenChange}
            onUpdated={onUpdated}
          />
        )}
      </DialogContent>
    </Dialog>
  );
}

function EditNetworkForm({
  network,
  onOpenChange,
  onUpdated,
}: {
  network: Network;
  onOpenChange: (open: boolean) => void;
  onUpdated?: () => void;
}) {
  const [isLoading, setIsLoading] = useState(false);
  // What the edit started from, so that saving sends only the user's changes.
  const [initial] = useState(() => ({
    gateway: network.gateway || undefined,
    ...parseDhcpForm(dhcpFormFrom(network)),
    externalAccess: network.externalAccess,
    metadataEnabled: network.metadataEnabled,
    resolverEnabled: network.resolverEnabled,
    privateObjectStorage: network.privateObjectStorage,
  }));
  const [gateway, setGateway] = useState(network.gateway ?? "");
  const [enableIpv6, setEnableIpv6] = useState(false);
  const [subnet6, setSubnet6] = useState("");
  const [ipv4, setIpv4] = useState(emptyIpv4Form);
  const [dhcp, setDhcp] = useState<DhcpFormState>(() => dhcpFormFrom(network));
  const [externalAccess, setExternalAccess] = useState(network.externalAccess);
  const [metadataEnabled, setMetadataEnabled] = useState(network.metadataEnabled);
  const [resolverEnabled, setResolverEnabled] = useState(network.resolverEnabled);
  const [privateObjectStorage, setPrivateObjectStorage] = useState(
    network.privateObjectStorage
  );

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!network.id) return;
    const ipv4Error = ipv4FormError(ipv4);
    if (ipv4Error) {
      toast.error(ipv4Error);
      return;
    }

    setIsLoading(true);
    try {
      await networksApi.update(network.id, {
        ...changedFields(initial, {
          gateway: gateway.trim() || undefined,
          ...parseDhcpForm(dhcp),
          externalAccess,
          metadataEnabled,
          resolverEnabled,
          privateObjectStorage,
        }),
        // Adding IPv6 is always safe (existing NICs stay v4). Without a
        // subnet, the server generates a ULA /64.
        ipv6Enabled: enableIpv6 ? true : undefined,
        subnet6: (enableIpv6 && subnet6.trim()) || undefined,
        // Adding IPv4 is as safe: existing NICs stay v6.
        ...parseIpv4Form(ipv4),
      });
      toast.success(`Network "${network.name}" updated`);
      onOpenChange(false);
      onUpdated?.();
    } catch (error) {
      toast.error(
        errorMessage(error, "Failed to update network")
      );
    } finally {
      setIsLoading(false);
    }
  };

  return (
    <>
      <DialogHeader>
        <DialogTitle>Edit {network.name}</DialogTitle>
      </DialogHeader>
      <DialogForm
        onSubmit={handleSubmit}
        disabled={isLoading}
        footer={
          <DialogSubmitFooter
            submitLabel="Save Changes"
            pendingLabel="Saving..."
            isPending={isLoading}
            onCancel={() => onOpenChange(false)}
          />
        }
      >
        <div className="grid gap-4 sm:grid-cols-3">
          {network.subnet6 ? (
            <Field
              id="editSubnet6"
              label="IPv6 subnet"
              hint={
                network.gateway6 && (
                  <>
                    Gateway{" "}
                    <span className="font-mono text-foreground">{network.gateway6}</span>
                  </>
                )
              }
            >
              <Input
                id="editSubnet6"
                value={network.subnet6}
                className="font-mono"
                disabled
              />
            </Field>
          ) : (
            <div className="space-y-2">
              <CheckboxField
                id="editEnableIpv6"
                label="IPv6 subnet"
                info="Leave it empty to generate a unique local (ULA) /64, or enter your own /64."
                checked={enableIpv6}
                onCheckedChange={setEnableIpv6}
                className="h-3.5 items-center"
              />
              <Input
                aria-label="IPv6 subnet (CIDR)"
                value={enableIpv6 ? subnet6 : ""}
                onChange={(e) => setSubnet6(e.target.value)}
                placeholder={enableIpv6 ? "Generate a ULA /64" : "Off"}
                className="font-mono"
                disabled={!enableIpv6}
              />
              {enableIpv6 && (
                <p className="text-xs text-muted-foreground">
                  Only interfaces created afterward get an IPv6 address.
                </p>
              )}
            </div>
          )}
          {network.subnet ? (
            <>
              <Field id="editSubnet" label="IPv4 subnet" hint="Can't be changed.">
                <Input
                  id="editSubnet"
                  value={network.subnet}
                  className="font-mono"
                  disabled
                />
              </Field>
              <Field
                id="editGateway"
                label="IPv4 gateway"
                hint="Can't be changed while VMs use the network."
              >
                <Input
                  id="editGateway"
                  placeholder="10.0.0.1"
                  value={gateway}
                  onChange={(e) => setGateway(e.target.value)}
                  className="font-mono"
                />
              </Field>
            </>
          ) : (
            <Ipv4Fields
              value={ipv4}
              onChange={setIpv4}
              hint="Only interfaces created afterward get an IPv4 address."
            />
          )}
        </div>
        <NetworkServicesFields
          hasIpv4={!!network.subnet || ipv4.enabled}
          externalAccess={externalAccess}
          onExternalAccessChange={setExternalAccess}
          nat64={network.nat64}
          uplinkWarning={!network.subnet && ipv4.enabled ? undefined : network.uplinkWarning}
          dhcp={dhcp}
          onDhcpChange={setDhcp}
          resolverEnabled={resolverEnabled}
          onResolverEnabledChange={setResolverEnabled}
          metadataEnabled={metadataEnabled}
          onMetadataEnabledChange={setMetadataEnabled}
          privateObjectStorage={privateObjectStorage}
          onPrivateObjectStorageChange={setPrivateObjectStorage}
          resolverAddresses={network.resolverAddresses}
        />
      </DialogForm>
    </>
  );
}
