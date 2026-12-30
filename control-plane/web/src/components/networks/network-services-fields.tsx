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
  externalAccess: boolean;
  onExternalAccessChange: (value: boolean) => void;
  nat64?: "off" | "gateway" | "network";
  /** Why guests may not get out after all. */
  uplinkWarning?: string | null;
  /** Whether the network has an IPv4 subnet, or gets one with this change. */
  hasIpv4: boolean;
  dhcp: DhcpFormState;
  onDhcpChange: (value: DhcpFormState) => void;
  resolverEnabled: boolean;
  onResolverEnabledChange: (value: boolean) => void;
  metadataEnabled: boolean;
  onMetadataEnabledChange: (value: boolean) => void;
  privateObjectStorage: boolean;
  onPrivateObjectStorageChange: (value: boolean) => void;
  /** Where an existing network's resolver answers, once it has been enabled. */
  resolverAddresses?: string[];
}

/**
 * What a network offers its guests: a way out of the project, DHCP, the built-in DNS resolver (STR-40),
 * the instance metadata service (STR-49) and a private way to the site's S3
 * gateway (#1683), plus the settings they share.
 * Shared by the create and edit network dialogs.
 *
 * They are separate switches because they are realized separately. DHCP
 * is OVN's responder; the resolver and the metadata service are addresses on
 * the network's own OVN localport, and both keep working with DHCP off.
 * Private object storage uses the resolver's address and its answers.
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
  externalAccess,
  onExternalAccessChange,
  nat64,
  uplinkWarning,
  hasIpv4,
  dhcp,
  onDhcpChange,
  resolverEnabled,
  onResolverEnabledChange,
  metadataEnabled,
  onMetadataEnabledChange,
  privateObjectStorage,
  onPrivateObjectStorageChange,
  resolverAddresses = [],
}: NetworkServicesFieldsProps) {
  return (
    <>
      {/* The same three columns as the fields around them. */}
      <div className="grid gap-4 border-t border-border pt-4 sm:grid-cols-3">
        <CheckboxField
          id="networkExternalAccess"
          label="External access"
          hint={
            externalAccess && !hasIpv4 && !uplinkWarning && nat64 ? (
              nat64 === "off" ? "Guests can't reach IPv4-only destinations. NAT64 is off."
                : "NAT64 needs the built-in resolver to supply IPv4-only names to guests."
            ) : externalAccess && uplinkWarning ? (
              <span className="text-warning text-pretty">{uplinkWarning}</span>
            ) : undefined
          }
          info="Lets guests reach the internet. When off, they reach only this project's other networks that have it off."
          checked={externalAccess}
          onCheckedChange={onExternalAccessChange}
        />
        <CheckboxField
          id="networkDhcp"
          label="OVN DHCP"
          info="Gives guests their address, gateway and DNS servers. Running guests get DNS changes at their next renewal. When off, cloud-init sets all of this once, when the VM is created."
          checked={dhcp.dhcpEnabled}
          onCheckedChange={(dhcpEnabled) =>
            onDhcpChange({ ...dhcp, dhcpEnabled })
          }
        />
        <CheckboxField
          id="networkResolver"
          label="Built-in DNS resolver"
          hint={
            !hasIpv4 && !resolverEnabled && externalAccess ? (
              <span className="text-warning">Guests query DNS servers directly and receive no NAT64 addresses from Strato.</span>
            ) : resolverEnabled && resolverAddresses.length > 0 ? (
              <>
                Answers at{" "}
                <span className="font-mono text-foreground">
                  {resolverAddresses.join(", ")}
                </span>
              </>
            ) : undefined
          }
          info="Answers for the DNS zones on this network and forwards other names through the host, so guests without external access can resolve them too."
          checked={resolverEnabled}
          onCheckedChange={onResolverEnabledChange}
        />
        <CheckboxField
          id="networkMetadata"
          label="Instance metadata service"
          info="Lets guests read their own metadata at fd00:ec2::254, or 169.254.169.254 over IPv4."
          checked={metadataEnabled}
          onCheckedChange={onMetadataEnabledChange}
        />
        <CheckboxField
          id="networkPrivateObjectStorage"
          label="Private object storage"
          hint={
            !privateObjectStorage
              ? undefined
              : !hasIpv4
                ? "Needs an IPv4 subnet."
                : !resolverEnabled
                  ? "Needs the built-in DNS resolver."
                  : undefined
          }
          info="Guests reach the site's S3 gateway through their host, so they can use buckets without external access. The gateway's name stays the same."
          checked={privateObjectStorage}
          onCheckedChange={onPrivateObjectStorageChange}
        />
      </div>
      <div className="grid gap-4 pt-1 sm:grid-cols-3">
        <Field
          id="dnsServers"
          label={resolverEnabled ? "Upstream DNS forwarders" : "DNS servers"}
          info={
            resolverEnabled
              ? "IPv4 or IPv6, separated by commas. The resolver asks these for names outside your zones. If empty, it refuses those names."
              : "IPv4 or IPv6, separated by commas. Given to guests over DHCP, or by cloud-init when DHCP is off."
          }
        >
          <Input
            id="dnsServers"
            placeholder="2606:4700:4700::1111, 1.1.1.1"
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
          info="Completes short hostnames. Needs at least two parts, such as internal.example."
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
    </>
  );
}
