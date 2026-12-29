"use client";

import { useState } from "react";

import { MetadataFields, projectNode, useMetadataDraft } from "@/components/metadata";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { dnsApi, type DNSZone } from "@/lib/api/platform-services";
import { changedFields } from "@/lib/changed-fields";

interface DNSZoneFormDialogProps {
  /** The zone to edit; omit to create one in `projectId`. */
  zone?: DNSZone;
  projectId: string;
  onClose: () => void;
  onSaved: () => void;
}

/** Creates a DNS zone or edits an existing one. */
export function DNSZoneFormDialog({
  zone,
  projectId,
  onClose,
  onSaved,
}: DNSZoneFormDialogProps) {
  const [initial] = useState({
    name: zone?.name ?? "",
    description: zone?.description ?? "",
  });
  const [name, setName] = useState(initial.name);
  const [description, setDescription] = useState(initial.description);
  const metadata = useMetadataDraft();
  const renaming = !!zone && name.trim() !== initial.name;

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={zone ? "Edit DNS Zone" : "Create DNS Zone"}
      info="Names in a zone resolve inside the networks it is attached to."
      submitLabel={zone ? "Save Changes" : "Create DNS Zone"}
      pendingLabel={zone ? "Saving…" : "Creating…"}
      disabled={!name.trim()}
      onSubmit={async () => {
        const data = { name: name.trim(), description: description.trim() };
        if (zone) await dnsApi.updateZone(zone.id, changedFields(initial, data));
        else await dnsApi.createZone({ ...data, projectId, ...metadata.changes() });
        onSaved();
      }}
      successMessage={zone ? "DNS zone updated" : "DNS zone created"}
      errorFallback="Failed to save DNS zone"
    >
      <Field
        id="zone-name"
        label="Name"
        hint={
          zone?.inboundEnabled
            ? "Can't be changed while the zone resolves from outside."
            : renaming
            ? `Every record moves to the new name. Lookups under ${initial.name} stop working.`
            : undefined
        }
      >
        <Input
          id="zone-name"
          value={name}
          onChange={(event) => setName(event.target.value)}
          placeholder="acme.internal"
          disabled={zone?.inboundEnabled}
          required
          autoFocus
        />
      </Field>
      <Field id="zone-description" label="Description (optional)">
        <Input
          id="zone-description"
          value={description}
          onChange={(event) => setDescription(event.target.value)}
        />
      </Field>
      {!zone && <MetadataFields draft={metadata} node={projectNode(projectId)} />}
    </FormDialog>
  );
}
