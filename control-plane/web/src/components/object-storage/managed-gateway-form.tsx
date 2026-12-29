"use client";

import { useState } from "react";
import { useQueryClient } from "@tanstack/react-query";

import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { Textarea } from "@/components/ui/textarea";
import {
  objectStorageGatewaysApi,
  type ObjectStorageDataLayout,
  type ObjectStorageGateway,
} from "@/lib/api/object-storage";
import { formatShortDate } from "@/lib/format-time";
import { objectStorageGatewayQuery } from "@/lib/hooks/use-object-storage";
import type { CephCluster } from "@/types/api";
import { GatewayState, RemoveGatewayButton, type GatewayFormProps } from "./gateway-dialog";

/** How many hosts with disks each one needs. The copies are as many as those of volumes. */
const layouts: Record<ObjectStorageDataLayout, { label: string; hosts: number }> = {
  replicated: { label: "Copies, as for volumes", hosts: 0 },
  "erasure-2-2": { label: "Two parts and two spare ones", hosts: 4 },
  "erasure-4-2": { label: "Four parts and two spare ones", hosts: 6 },
};

/** Has the site's own Ceph cluster run an S3 gateway, or changes the one it runs. */
export function ManagedGatewayForm({
  site,
  gateway,
  management,
  header,
  onClose,
}: GatewayFormProps & {
  management: CephCluster["management"];
}) {
  const queryClient = useQueryClient();
  const managed = gateway?.managed;
  // Undefined until typed in, so the fields show what the site has.
  const [draft, setDraft] = useState<
    Partial<Record<"hostname" | "port" | "virtualAddress" | "caCertificates", string>>
  >({});
  const [chosenLayout, setChosenLayout] = useState<ObjectStorageDataLayout>();
  // The cluster keeps it even after its gateway is removed.
  const fixedLayout = managed?.dataLayout ?? management?.objectDataLayout;
  const layout = fixedLayout ?? chosenLayout;
  const [certificate, setCertificate] = useState("");
  const [privateKey, setPrivateKey] = useState("");
  const values = {
    hostname: managed?.hostname ?? "",
    port: String(managed?.port ?? 443),
    virtualAddress: managed?.virtualAddress ?? "",
    caCertificates: gateway?.caCertificates ?? "",
    ...draft,
  };
  const hostsWithDisks =
    management?.hosts.filter(({ disks }) => disks.some(({ state }) => state === "up")).length ?? 0;
  const set = (key: keyof typeof values) => (event: { target: { value: string } }) =>
    setDraft((last) => ({ ...last, [key]: event.target.value }));

  const pem = (
    id: string,
    label: string,
    info: string,
    value: string,
    onChange: (event: { target: { value: string } }) => void,
    isRequired: boolean
  ) => (
    <Field
      id={id}
      label={label}
      info={info}
      hint={isRequired || !managed ? undefined : "Empty keeps the stored one."}
    >
      <Textarea
        id={id}
        className="max-h-32 font-mono text-xs"
        rows={3}
        placeholder="-----BEGIN …"
        value={value}
        onChange={onChange}
        required={isRequired}
        autoComplete="off"
        spellCheck={false}
      />
    </Field>
  );

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="S3 Gateway"
      info={`The Ceph cluster of ${site.name} runs it on the hosts with its monitors, behind one address that moves to another host when one fails. Projects can then reserve space and create buckets.`}
      submitLabel={managed ? "Save Changes" : "Set Up Gateway"}
      onSubmit={async () => {
        await objectStorageGatewaysApi.saveManaged(site.id, {
          hostname: values.hostname.trim(),
          port: Number(values.port),
          virtualAddress: values.virtualAddress.trim(),
          certificate: certificate.trim() || undefined,
          privateKey: privateKey.trim() || undefined,
          caCertificates: values.caCertificates.trim() || undefined,
          dataLayout: layout,
        });
        await queryClient.invalidateQueries({
          queryKey: objectStorageGatewayQuery(site.id).queryKey,
        });
      }}
      successMessage={managed ? "Changing the S3 gateway" : "Setting up the S3 gateway"}
      errorFallback="Failed to save the S3 gateway"
      size="lg"
    >
      {header}
      {gateway && managed && <ManagedGatewayState gateway={gateway} managed={managed} />}
      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="gateway-hostname" label="Host name" info="The name that S3 clients use.">
          <Input
            id="gateway-hostname"
            className="font-mono"
            placeholder="s3.example.com"
            value={values.hostname}
            onChange={set("hostname")}
            required
            autoComplete="off"
          />
        </Field>
        <Field id="gateway-port" label="Port" info="Must be free on the hosts with monitors.">
          <Input
            id="gateway-port"
            type="number"
            min={1}
            max={65535}
            className="font-mono"
            value={values.port}
            onChange={set("port")}
            required
          />
        </Field>
        <Field
          id="gateway-address"
          label="Address"
          info="An unused IP address in the network of the cluster's hosts."
          hint={
            values.hostname && values.virtualAddress
              ? `Point ${values.hostname} at it in your DNS.`
              : undefined
          }
        >
          <Input
            id="gateway-address"
            className="font-mono"
            placeholder="10.0.0.50"
            value={values.virtualAddress}
            onChange={set("virtualAddress")}
            required
            autoComplete="off"
          />
        </Field>
        <Field
          id="gateway-layout"
          label="How objects are kept"
          info="Parts take less space than copies: two and two take 2 GB for 1 GB, four and two take 1.5 GB. Each part goes to another host, so they need disks on four or six hosts. Any two hosts can then be lost."
          hint="Can't be changed later."
        >
          <NativeSelect
            id="gateway-layout"
            value={layout ?? "replicated"}
            onChange={(event) => setChosenLayout(event.target.value as ObjectStorageDataLayout)}
            disabled={!!fixedLayout}
          >
            {Object.entries(layouts).map(([value, { label, hosts }]) => (
              <option key={value} value={value} disabled={hosts > hostsWithDisks}>
                {label}
                {hosts > hostsWithDisks && ` (needs ${hosts} hosts)`}
              </option>
            ))}
          </NativeSelect>
        </Field>
      </div>
      {pem(
        "gateway-certificate",
        "Certificate",
        "For the host name, in PEM form, followed by those between it and its authority. Strato doesn't renew it.",
        certificate,
        (event) => setCertificate(event.target.value),
        !managed || !!privateKey
      )}
      {pem(
        "gateway-privateKey",
        "Private key",
        "Of the certificate, in PEM form and without a passphrase. Stored encrypted and never shown again.",
        privateKey,
        (event) => setPrivateKey(event.target.value),
        !managed
      )}
      <Field
        id="gateway-ca"
        label="CA certificates (optional)"
        info="In PEM form, if a private authority signed the certificate. The site's agents then trust it. Clients have to as well."
      >
        <Textarea
          id="gateway-ca"
          className="max-h-32 font-mono text-xs"
          rows={2}
          value={values.caCertificates}
          onChange={set("caCertificates")}
        />
      </Field>
      {managed && (
        <RemoveGatewayButton
          site={site}
          description={`Stop the S3 gateway of ${site.name}? Projects have to release their space first.`}
          onClose={onClose}
        />
      )}
    </FormDialog>
  );
}

function ManagedGatewayState({
  gateway,
  managed,
}: {
  gateway: ObjectStorageGateway;
  managed: NonNullable<ObjectStorageGateway["managed"]>;
}) {
  const expiry = managed.certificateExpiresAt ? new Date(managed.certificateExpiresAt) : null;
  const [now] = useState(() => Date.now());
  const isEnding = !!expiry && expiry.getTime() - now < 21 * 86_400_000;
  return (
    <div className="space-y-2">
      {managed.isRunning ? (
        <GatewayState gateway={gateway} />
      ) : (
        <p className="rounded-lg border p-3 text-sm text-muted-foreground">
          The cluster is setting it up. This takes a few minutes.
        </p>
      )}
      {/* A gateway that runs can have one too, such as a change that nobody makes. */}
      {managed.issue && <p className="text-sm text-destructive">{managed.issue}</p>}
      <p className="text-xs text-muted-foreground">
        {managed.hostnames.length > 0 && `Runs on ${managed.hostnames.join(", ")}. `}
        {expiry && (
          <span className={isEnding ? "text-destructive" : undefined}>
            The certificate {expiry.getTime() < now ? "ended" : "ends"} on{" "}
            {formatShortDate(expiry)}.
          </span>
        )}
      </p>
    </div>
  );
}
