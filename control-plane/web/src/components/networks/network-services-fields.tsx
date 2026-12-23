"use client";

import { CheckboxField } from "@/components/ui/checkbox-field";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";

/**
 * DHCP/DNS form state, shared by the create and edit network dialogs. DNS
 * servers and lease time are held as strings while editing and normalized on
 * submit via {@link parseDhcpForm}.
 */
export interface DhcpFormState {
  dhcpEnabled: boolean;
  /** Comma- or space-separated list while editing. */
  dnsServers: string;
  domainName: string;
  /** Seconds, as a string while editing. */
  leaseTime: string;
}

export const emptyDhcpForm: DhcpFormState = {
  dhcpEnabled: true,
  dnsServers: "",
  domainName: "",
  leaseTime: "",
};

/**
 * Normalizes the string-backed form into request fields.
 *
 * An emptied search domain goes out as `""`, not `undefined`: the update
 * endpoint reads an absent field as "leave alone", so sending `undefined` would
 * make clearing the field impossible — and would leave a network holding a
 * domain that predates validation permanently unsaveable, since every later
 * edit resubmits the whole form and fails on a value the user did try to
 * remove. The empty string is the documented clearing gesture, and the create
 * path reads it as absent.
 */
export function parseDhcpForm(form: DhcpFormState): {
  dhcpEnabled: boolean;
  dnsServers: string[];
  domainName: string;
  leaseTime?: number;
} {
  const dnsServers = form.dnsServers
    .split(/[\s,]+/)
    .map((s) => s.trim())
    .filter(Boolean);
  const leaseTime = form.leaseTime.trim()
    ? Number(form.leaseTime.trim())
    : undefined;
  return {
    dhcpEnabled: form.dhcpEnabled,
    dnsServers,
    domainName: form.domainName.trim(),
    leaseTime: Number.isFinite(leaseTime) ? leaseTime : undefined,
  };
}

interface NetworkServicesFieldsProps {
  dhcp: DhcpFormState;
  onDhcpChange: (value: DhcpFormState) => void;
  resolverEnabled: boolean;
  onResolverEnabledChange: (value: boolean) => void;
  metadataEnabled: boolean;
  onMetadataEnabledChange: (value: boolean) => void;
  /** Where an existing network's resolver answers, once it has been enabled. */
  resolverAddresses?: string[];
}

/**
 * What a network offers its guests: DHCP, the built-in DNS resolver (STR-40)
 * and the instance metadata service (STR-49), plus the settings they share.
 * Shared by the create and edit network dialogs.
 *
 * The three are separate switches because they are realized separately. DHCP
 * is OVN's responder; the resolver and the metadata service are addresses on
 * the network's own OVN localport, and both keep working with DHCP off.
 *
 * DHCP decides how guests are addressed: when enabled, agents program OVN's
 * DHCP responder to deliver the control-plane-allocated IP plus the DNS and
 * lease config. The DNS servers and search domain reach guests either way —
 * over DHCP when it's on, and through cloud-init's `nameservers` block on
 * statically addressed NICs when it's off — so only lease time is gated on the
 * checkbox. The two paths differ in when they converge, which the help text
 * spells out: DHCP guests re-read the config on renew, while the NoCloud seed
 * keys on a stable `instance-id`, so a static NIC applies this DNS once at VM
 * creation and never again.
 *
 * The resolver changes what the DNS servers mean: with it on, those addresses
 * are its upstream forwarders rather than what guests are told. The field is
 * relabelled but otherwise unchanged, so the two readings share one input.
 */
export function NetworkServicesFields({
  dhcp,
  onDhcpChange,
  resolverEnabled,
  onResolverEnabledChange,
  metadataEnabled,
  onMetadataEnabledChange,
  resolverAddresses = [],
}: NetworkServicesFieldsProps) {
  return (
    <div className="space-y-4 rounded-md border border-border p-4">
      <div className="grid gap-4 sm:grid-cols-3">
        <CheckboxField
          id="networkDhcp"
          label="OVN DHCP"
          hint="Answers guests with their allocated IP and gateway. DNS edits reach running guests on their next renew. When off, cloud-init sets addresses and DNS once, at VM creation."
          checked={dhcp.dhcpEnabled}
          onCheckedChange={(dhcpEnabled) =>
            onDhcpChange({ ...dhcp, dhcpEnabled })
          }
        />
        <CheckboxField
          id="networkResolver"
          label="Built-in DNS resolver"
          hint={
            <>
              Serves the DNS zones attached to this network, and forwards other
              names through the hypervisor, so guests without external access can
              still resolve them.
              {resolverEnabled && resolverAddresses.length > 0 && (
                <span className="mt-1 block">
                  Answers at{" "}
                  <span className="font-mono text-foreground">
                    {resolverAddresses.join(", ")}
                  </span>
                </span>
              )}
            </>
          }
          checked={resolverEnabled}
          onCheckedChange={onResolverEnabledChange}
        />
        <CheckboxField
          id="networkMetadata"
          label="Instance metadata service"
          hint="Lets guests read their own metadata at 169.254.169.254, and at fd00:ec2::254 on dual-stack networks. Turning it off removes the address."
          checked={metadataEnabled}
          onCheckedChange={onMetadataEnabledChange}
        />
      </div>
      <div className="grid gap-4 sm:grid-cols-3">
        <Field
          id="dnsServers"
          label={resolverEnabled ? "Upstream DNS forwarders" : "DNS servers"}
          hint={
            resolverEnabled
              ? "IPv4 or IPv6, separated by commas. The resolver asks these for names it doesn't serve; left empty, it refuses them."
              : "IPv4 or IPv6, separated by commas. Given to guests over DHCP, or by cloud-init when DHCP is off."
          }
        >
          <Input
            id="dnsServers"
            placeholder="1.1.1.1, 8.8.8.8"
            value={dhcp.dnsServers}
            onChange={(e) =>
              onDhcpChange({ ...dhcp, dnsServers: e.target.value })
            }
            className="font-mono"
          />
        </Field>
        <Field
          id="domainName"
          label="Search domain (optional)"
          hint="Added to unqualified hostname lookups. Needs at least two labels, like a DNS zone name."
        >
          <Input
            id="domainName"
            placeholder="internal.example.com"
            value={dhcp.domainName}
            onChange={(e) =>
              onDhcpChange({ ...dhcp, domainName: e.target.value })
            }
          />
        </Field>
        <Field id="leaseTime" label="DHCP lease (seconds, optional)">
          <Input
            id="leaseTime"
            type="number"
            min={1}
            placeholder="3600"
            value={dhcp.leaseTime}
            onChange={(e) =>
              onDhcpChange({ ...dhcp, leaseTime: e.target.value })
            }
            className="font-mono"
            disabled={!dhcp.dhcpEnabled}
          />
        </Field>
      </div>
    </div>
  );
}
