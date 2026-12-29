"use client";

import { useState } from "react";

import { Button } from "@/components/ui/button";
import { CheckboxField } from "@/components/ui/checkbox-field";
import { CopyableCode } from "@/components/ui/copyable-code";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import {
  objectStorageApi,
  type Bucket,
  type ObjectStorageKey,
  type ObjectStorageSpace,
} from "@/lib/api/object-storage";
import type { Site } from "@/types/api";

const MAX_BUCKETS = 50;

const inDays = (days: number) =>
  days ? new Date(Date.now() + days * 86_400_000).toISOString() : undefined;

export function CreateKeyDialog({
  projectId,
  spaces,
  buckets,
  sites,
  onClose,
  onCreated,
}: {
  projectId: string;
  spaces: ObjectStorageSpace[];
  buckets: Bucket[];
  sites: Site[];
  onClose: () => void;
  onCreated: (key: ObjectStorageKey) => void;
}) {
  const usable = buckets.filter(({ status }) => status !== "deleting");
  // A key belongs to one site, so only sites with buckets make sense.
  const places = spaces.filter(({ siteId }) => usable.some((bucket) => bucket.siteId === siteId));
  const [name, setName] = useState("");
  const [siteId, setSiteId] = useState(places.length === 1 ? places[0].siteId : "");
  const [access, setAccess] = useState<ObjectStorageKey["access"]>("read");
  const [bucketIds, setBucketIds] = useState<string[]>([]);
  const [days, setDays] = useState(0);
  const choices = usable.filter((bucket) => bucket.siteId === siteId);

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="Create Access Key"
      info="For S3 clients outside Strato. The key opens only the buckets you choose, and can't create, delete or change buckets."
      submitLabel="Create Access Key"
      pendingLabel="Creating…"
      disabled={
        !name.trim() || !siteId || bucketIds.length === 0 || bucketIds.length > MAX_BUCKETS
      }
      onSubmit={async () => {
        onCreated(
          await objectStorageApi.createKey(projectId, siteId, {
            name: name.trim(),
            access,
            bucketIds,
            expiresAt: inDays(days),
          })
        );
      }}
      successMessage={`Access key "${name.trim()}" created`}
      errorFallback="Failed to create access key"
      size="lg"
    >
      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="key-name" label="Name">
          <Input
            id="key-name"
            value={name}
            onChange={(event) => setName(event.target.value)}
            placeholder="backup"
            maxLength={100}
            required
            autoFocus
          />
        </Field>
        <Field id="key-site" label="Site">
          <NativeSelect
            id="key-site"
            value={siteId}
            onChange={(event) => {
              setSiteId(event.target.value);
              setBucketIds([]);
            }}
            required
          >
            <option value="">Select a site</option>
            {places.map((space) => (
              <option key={space.siteId} value={space.siteId}>
                {sites.find((site) => site.id === space.siteId)?.name ?? space.siteId}
              </option>
            ))}
          </NativeSelect>
        </Field>
        <Field id="key-access" label="Access">
          <NativeSelect
            id="key-access"
            value={access}
            onChange={(event) => setAccess(event.target.value as ObjectStorageKey["access"])}
          >
            <option value="read">Read objects</option>
            <option value="readWrite">Read, write and delete objects</option>
          </NativeSelect>
        </Field>
        <Field id="key-days" label="Expires after (days)">
          <Input
            id="key-days"
            type="number"
            min={1}
            max={36500}
            placeholder="Never"
            value={days || ""}
            onChange={(event) => setDays(Number(event.target.value))}
          />
        </Field>
      </div>
      <fieldset className="space-y-2">
        <legend className="mb-2 text-sm font-medium">Buckets</legend>
        {choices.length === 0 ? (
          <p className="text-xs text-muted-foreground">Select a site to see its buckets.</p>
        ) : (
          <div className="grid max-h-44 gap-2 overflow-y-auto rounded-lg border p-3 sm:grid-cols-2">
            {choices.map((bucket) => (
              <CheckboxField
                key={bucket.id}
                id={`key-bucket-${bucket.id}`}
                label={bucket.name}
                checked={bucketIds.includes(bucket.id)}
                onCheckedChange={(checked) =>
                  setBucketIds((current) =>
                    checked ? [...current, bucket.id] : current.filter((id) => id !== bucket.id)
                  )
                }
              />
            ))}
          </div>
        )}
        {bucketIds.length > MAX_BUCKETS && (
          <p role="alert" className="text-xs text-destructive">
            A key can open {MAX_BUCKETS} buckets at most.
          </p>
        )}
      </fieldset>
    </FormDialog>
  );
}

export function RotateKeyDialog({
  accessKey,
  onClose,
  onCreated,
}: {
  accessKey: ObjectStorageKey;
  onClose: () => void;
  onCreated: (key: ObjectStorageKey) => void;
}) {
  const [hours, setHours] = useState("24");
  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={`Rotate ${accessKey.name}`}
      description="Creates a new key that can do the same. Give it to your clients before the old one ends."
      submitLabel="Create New Key"
      pendingLabel="Creating…"
      onSubmit={async () => {
        onCreated(await objectStorageApi.rotateKey(accessKey, { overlapHours: Number(hours) }));
      }}
      successMessage={`Access key "${accessKey.name}" rotated`}
      errorFallback="Failed to rotate access key"
    >
      <Field id="rotate-hours" label="The old key">
        <NativeSelect
          id="rotate-hours"
          value={hours}
          onChange={(event) => setHours(event.target.value)}
        >
          <option value="0">Stops working now</option>
          <option value="1">Works for another hour</option>
          <option value="24">Works for another day</option>
          <option value="168">Works for another week</option>
          <option value="720">Works for another 30 days</option>
        </NativeSelect>
      </Field>
    </FormDialog>
  );
}

/** The only time that a key's secret is shown. */
export function KeySecretDialog({
  accessKey,
  onClose,
}: {
  accessKey: ObjectStorageKey;
  onClose: () => void;
}) {
  return (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      {/* A click beside the dialog mustn't lose the secret. */}
      <DialogContent size="lg" onInteractOutside={(event) => event.preventDefault()}>
        <DialogHeader>
          <DialogTitle>Access Key Created</DialogTitle>
          <DialogDescription>
            Copy the secret now. You can&apos;t see it again after you close this dialog.
          </DialogDescription>
        </DialogHeader>
        <div className="min-w-0 space-y-4">
          <CopyableCode
            label="Access key ID"
            value={accessKey.accessKeyId}
            copyLabel="Copy access key ID"
            toastMessage="Access key ID copied to clipboard"
          />
          <CopyableCode
            label="Secret access key"
            value={accessKey.secretAccessKey ?? ""}
            copyLabel="Copy secret access key"
            toastMessage="Secret access key copied to clipboard"
            wrap
          />
          <CopyableCode
            label="Endpoint"
            value={accessKey.endpoint}
            copyLabel="Copy endpoint"
            toastMessage="Endpoint copied to clipboard"
            hint="Set your client to path-style addresses. The key works once its status is Ready."
          />
        </div>
        <DialogFooter>
          <Button onClick={onClose}>Done</Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
