"use client";

import { useState } from "react";

import { MetadataFields, projectNode, useMetadataDraft } from "@/components/metadata";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import {
  dnsApi,
  type DNSRecord,
  type DNSZone,
} from "@/lib/api/platform-services";
import { changedFields } from "@/lib/changed-fields";

const VALUE_HINTS: Record<DNSRecord["type"], { example: string; hint?: string }> =
  {
    A: { example: "10.0.0.25" },
    AAAA: { example: "fd00::25" },
    CNAME: { example: "web.acme.internal" },
    TXT: { example: "v=spf1 -all" },
    SRV: {
      example: "10 5 5432 db.acme.internal",
      hint: "Priority, weight, port and target, separated by spaces.",
    },
    PTR: { example: "web.acme.internal" },
  };

const RECORD_TYPES = Object.keys(VALUE_HINTS) as DNSRecord["type"][];

interface DNSRecordFormDialogProps {
  zone: DNSZone;
  /** The record to edit; omit to create one. */
  record?: DNSRecord;
  onClose: () => void;
  onSaved: () => void;
}

/** Creates a DNS record or edits an existing one. */
export function DNSRecordFormDialog({
  zone,
  record,
  onClose,
  onSaved,
}: DNSRecordFormDialogProps) {
  const [name, setName] = useState(record?.name ?? "@");
  const [type, setType] = useState<DNSRecord["type"]>(record?.type ?? "A");
  const [initial] = useState({
    value: record?.value ?? "",
    ttl: record?.ttl ?? 300,
  });
  const [value, setValue] = useState(initial.value);
  const [ttl, setTTL] = useState(String(initial.ttl));
  const metadata = useMetadataDraft();

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={record ? "Edit DNS Record" : "Create DNS Record"}
      description={
        record
          ? `To change the name or type of ${record.fqdn}, delete it and create a new record.`
          : `Add a record to ${zone.name}.`
      }
      submitLabel={record ? "Save Changes" : "Create Record"}
      pendingLabel={record ? "Saving…" : "Creating…"}
      disabled={!value.trim() || !ttl}
      onSubmit={async () => {
        const data = { value: value.trim(), ttl: Number(ttl) };
        if (record) {
          // A TTL applies to every record with this name and type, so sending
          // an untouched one could undo a change made to any of them.
          await dnsApi.updateRecord(
            zone.id,
            record.id,
            changedFields(initial, data)
          );
        } else {
          await dnsApi.createRecord(zone.id, {
            ...data,
            name: name.trim() || "@",
            type,
            ...metadata.changes(),
          });
        }
        onSaved();
      }}
      successMessage={record ? "DNS record updated" : "DNS record created"}
      errorFallback="Failed to save DNS record"
    >
      <div className="grid gap-4 sm:grid-cols-[1fr_8rem]">
        <Field
          id="record-name"
          label="Name"
          info={`Relative to ${zone.name}. Use @ for the zone itself.`}
        >
          <Input
            id="record-name"
            value={name}
            onChange={(event) => setName(event.target.value)}
            disabled={!!record}
          />
        </Field>
        <Field id="record-type" label="Type">
          <NativeSelect
            id="record-type"
            value={type}
            onChange={(event) =>
              setType(event.target.value as DNSRecord["type"])
            }
            disabled={!!record}
          >
            {RECORD_TYPES.map((option) => (
              <option key={option}>{option}</option>
            ))}
          </NativeSelect>
        </Field>
      </div>
      <Field id="record-value" label="Value" info={VALUE_HINTS[type].hint}>
        <Input
          id="record-value"
          className="font-mono"
          value={value}
          onChange={(event) => setValue(event.target.value)}
          placeholder={VALUE_HINTS[type].example}
          required
        />
      </Field>
      <Field
        id="record-ttl"
        label="TTL (seconds)"
        hint="Shared by every record with the same name and type."
      >
        <Input
          id="record-ttl"
          type="number"
          min={1}
          max={31536000}
          value={ttl}
          onChange={(event) => setTTL(event.target.value)}
          required
        />
      </Field>
      {!record && (
        <MetadataFields
          draft={metadata}
          node={{ type: "dns_zone", id: zone.id }}
          place={projectNode(zone.projectId)}
        />
      )}
    </FormDialog>
  );
}
