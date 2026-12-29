"use client";

import { useState } from "react";

import { MetadataFields, projectNode, useMetadataDraft } from "@/components/metadata";
import { CheckboxField } from "@/components/ui/checkbox-field";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { bucketsApi, type Bucket, type ObjectStorageSpace } from "@/lib/api/object-storage";
import { changedFields } from "@/lib/changed-fields";
import { usePermissions } from "@/lib/hooks";
import type { Site } from "@/types/api";

const MAX_DAYS = 36500;

/** Creates a bucket or edits an existing one. */
export function BucketFormDialog({
  bucket,
  projectId,
  spaces,
  sites,
  onClose,
  onSaved,
}: {
  /** The bucket to edit; omit to create one. */
  bucket?: Bucket;
  projectId: string;
  /** Where the project can have buckets. */
  spaces: ObjectStorageSpace[];
  sites: Site[];
  onClose: () => void;
  onSaved: () => void;
}) {
  const [initial] = useState({
    versioning: bucket?.versioning ?? false,
    publicRead: bucket?.publicRead ?? false,
    expirationDays: bucket?.expirationDays ?? 0,
    noncurrentExpirationDays: bucket?.noncurrentExpirationDays ?? 0,
  });
  const [name, setName] = useState(bucket?.name ?? "");
  const [siteId, setSiteId] = useState(
    bucket?.siteId ?? (spaces.length === 1 ? spaces[0].siteId : "")
  );
  const [objectLock, setObjectLock] = useState(bucket?.objectLock ?? false);
  const [settings, setSettings] = useState(initial);
  const metadata = useMetadataDraft();
  const { permissions } = usePermissions([
    {
      key: "publish",
      action: "bucket:publish",
      node: bucket ? { type: "bucket", id: bucket.id } : { type: "project", id: projectId },
    },
  ]);
  const siteName = (id: string) => sites.find((site) => site.id === id)?.name ?? id;
  const versioning = objectLock || settings.versioning;

  const save = async () => {
    if (bucket) {
      await bucketsApi.update(bucket.id, changedFields(initial, { ...settings, versioning }));
    } else {
      await bucketsApi.create({
        name: name.trim(),
        projectId,
        siteId,
        objectLock,
        versioning,
        publicRead: settings.publicRead,
        expirationDays: settings.expirationDays || undefined,
        noncurrentExpirationDays: settings.noncurrentExpirationDays || undefined,
        ...metadata.changes(),
      });
    }
    onSaved();
  };

  const days = (
    key: "expirationDays" | "noncurrentExpirationDays",
    label: string,
    info: string
  ) => (
    <Field id={`bucket-${key}`} label={label} info={info}>
      <Input
        id={`bucket-${key}`}
        type="number"
        min={1}
        max={MAX_DAYS}
        placeholder="Never"
        value={settings[key] || ""}
        onChange={(event) =>
          setSettings((current) => ({ ...current, [key]: Number(event.target.value) }))
        }
      />
    </Field>
  );

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={bucket ? `Edit ${bucket.name}` : "Create Bucket"}
      submitLabel={bucket ? "Save Changes" : "Create Bucket"}
      pendingLabel={bucket ? "Saving…" : "Creating…"}
      disabled={!name.trim() || !siteId}
      onSubmit={save}
      successMessage={bucket ? `Bucket "${name}" updated` : `Creating bucket "${name.trim()}"`}
      errorFallback="Failed to save bucket"
      size="lg"
    >
      {!bucket && (
        <div className="grid gap-4 sm:grid-cols-2">
          <Field
            id="bucket-name"
            label="Name"
            hint="Can't be changed after creation."
            info="3 to 63 lowercase letters, digits and hyphens. Unique within the organization at the site."
          >
            <Input
              id="bucket-name"
              value={name}
              onChange={(event) => setName(event.target.value)}
              placeholder="assets"
              pattern="[a-z0-9][a-z0-9\-]{1,61}[a-z0-9]"
              title="3 to 63 lowercase letters, digits and hyphens"
              maxLength={63}
              required
              autoFocus
            />
          </Field>
          <Field id="bucket-site" label="Site" info="Where the project has reserved space.">
            <NativeSelect
              id="bucket-site"
              value={siteId}
              onChange={(event) => setSiteId(event.target.value)}
              required
            >
              <option value="">Select a site</option>
              {spaces.map((space) => (
                <option key={space.siteId} value={space.siteId}>
                  {siteName(space.siteId)}
                </option>
              ))}
            </NativeSelect>
          </Field>
        </div>
      )}
      <div className="grid gap-4 sm:grid-cols-2">
        <CheckboxField
          id="bucket-versioning"
          label="Versioning"
          hint={objectLock ? "Object lock needs it." : undefined}
          info="Keeps earlier versions of objects that are overwritten or deleted. They take up space too."
          checked={versioning}
          disabled={objectLock}
          onCheckedChange={(checked) =>
            setSettings((current) => ({ ...current, versioning: checked }))
          }
        />
        {!bucket && (
          <CheckboxField
            id="bucket-lock"
            label="Object lock"
            hint="Can only be chosen now."
            info="Lets clients protect versions from deletion for a time. Not even Strato can delete them before that."
            checked={objectLock}
            onCheckedChange={setObjectLock}
          />
        )}
        {(permissions.publish || settings.publicRead) && (
          <CheckboxField
            id="bucket-public"
            label="Public"
            hint="Anyone can read its objects."
            info="Without signing in, if they know an object's name. Nobody can list the objects or change them without a key."
            checked={settings.publicRead}
            onCheckedChange={(checked) =>
              setSettings((current) => ({ ...current, publicRead: checked }))
            }
          />
        )}
      </div>
      <div className="grid gap-4 sm:grid-cols-2">
        {days(
          "expirationDays",
          "Delete objects after (days)",
          "Counted from when an object was written. Empty keeps objects."
        )}
        {versioning &&
          days(
            "noncurrentExpirationDays",
            "Delete old versions after (days)",
            "Counted from when a version was replaced or deleted. Empty keeps them."
          )}
      </div>
      {!bucket && <MetadataFields draft={metadata} node={projectNode(projectId)} />}
    </FormDialog>
  );
}

/** Asks for the bucket's name, since nothing brings the objects back. */
export function EmptyBucketDialog({
  bucket,
  onClose,
  onSaved,
}: {
  bucket: Bucket;
  onClose: () => void;
  onSaved: () => void;
}) {
  const [name, setName] = useState("");
  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={`Empty ${bucket.name}`}
      description="Deletes all objects, their earlier versions and unfinished uploads. This can't be undone."
      submitLabel="Delete All Objects"
      pendingLabel="Starting…"
      destructive
      disabled={name !== bucket.name}
      onSubmit={async () => {
        await bucketsApi.empty(bucket.id);
        onSaved();
      }}
      successMessage={`Emptying ${bucket.name}`}
      errorFallback="Failed to empty bucket"
    >
      <Field id="empty-name" label="Name of the bucket" hint={`Type ${bucket.name} to confirm.`}>
        <Input
          id="empty-name"
          value={name}
          onChange={(event) => setName(event.target.value)}
          autoComplete="off"
          autoFocus
        />
      </Field>
    </FormDialog>
  );
}
