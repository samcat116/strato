import { CheckboxField } from "@/components/ui/checkbox-field";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";

/** The IPv4 subnet that someone may add to a network. */
export interface Ipv4Form {
  enabled: boolean;
  subnet: string;
  gateway: string;
}

export const emptyIpv4Form: Ipv4Form = { enabled: false, subnet: "", gateway: "" };

// A loose sanity check; the server is the source of truth for CIDR validity.
const CIDR_PATTERN = /^(\d{1,3}\.){3}\d{1,3}\/\d{1,2}$/;

/** What is wrong with the form, or null. */
export function ipv4FormError(form: Ipv4Form): string | null {
  if (!form.enabled || CIDR_PATTERN.test(form.subnet.trim())) return null;
  return "Enter the IPv4 subnet in CIDR notation, e.g. 10.0.0.0/24";
}

/** The form as request fields: none without IPv4. */
export function parseIpv4Form(form: Ipv4Form): { subnet?: string; gateway?: string } {
  if (!form.enabled) return {};
  return { subnet: form.subnet.trim(), gateway: form.gateway.trim() || undefined };
}

/** Two cells of a dialog's grid: whether the network gets IPv4, and which. */
export function Ipv4Fields({
  value,
  onChange,
  hint,
}: {
  value: Ipv4Form;
  onChange: (value: Ipv4Form) => void;
  /** Something people must not miss about adding it. */
  hint?: string;
}) {
  return (
    <>
      <div className="space-y-2">
        <CheckboxField
          id="networkIpv4Enabled"
          label="IPv4 subnet"
          info="Also gives VMs an IPv4 address, from /8 to /30. They need one to reach services without IPv6, such as GitHub, and to use floating IPs and load balancers."
          checked={value.enabled}
          onCheckedChange={(enabled) => onChange({ ...value, enabled })}
          className="h-3.5 items-center"
        />
        <Input
          id="networkSubnet"
          aria-label="IPv4 subnet (CIDR)"
          placeholder={value.enabled ? "10.0.0.0/24" : "Off"}
          value={value.enabled ? value.subnet : ""}
          onChange={(e) => onChange({ ...value, subnet: e.target.value })}
          className="font-mono"
          disabled={!value.enabled}
        />
        {hint && value.enabled && <p className="text-xs text-muted-foreground">{hint}</p>}
      </div>
      <Field
        id="networkGateway"
        label="IPv4 gateway (optional)"
        info="Defaults to the first host address. It can't be changed while VMs use the network."
      >
        <Input
          id="networkGateway"
          placeholder={value.enabled ? "10.0.0.1" : "Off"}
          value={value.enabled ? value.gateway : ""}
          onChange={(e) => onChange({ ...value, gateway: e.target.value })}
          className="font-mono"
          disabled={!value.enabled}
        />
      </Field>
    </>
  );
}
