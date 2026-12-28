"use client";

import { useState } from "react";
import { changedFields } from "@/lib/changed-fields";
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
import { NativeSelect } from "@/components/ui/native-select";
import {
  useCreateSSFStream,
  useUpdateSSFStream,
  ssfStreamErrorMessage,
} from "@/lib/hooks/use-ssf-streams";
import { toast } from "sonner";
import type { SSFStream, UpdateSSFStreamRequest } from "@/types/api";

interface SSFStreamDialogProps {
  orgId: string;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  /** When set, the dialog edits this stream instead of creating one. */
  stream?: SSFStream | null;
}

export function SSFStreamDialog({
  orgId,
  open,
  onOpenChange,
  stream,
}: SSFStreamDialogProps) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent size="xl">
        {/* Radix unmounts the content when closed, so the form below mounts
            fresh on every open and its useState initializers do the prefill. */}
        <StreamForm
          key={stream?.id ?? "create"}
          orgId={orgId}
          stream={stream}
          onOpenChange={onOpenChange}
        />
      </DialogContent>
    </Dialog>
  );
}

function StreamForm({
  orgId,
  stream,
  onOpenChange,
}: {
  orgId: string;
  stream?: SSFStream | null;
  onOpenChange: (open: boolean) => void;
}) {
  const isEdit = !!stream;
  const createStream = useCreateSSFStream(orgId);
  const updateStream = useUpdateSSFStream(orgId);
  const isPending = createStream.isPending || updateStream.isPending;

  const [name, setName] = useState(stream?.name ?? "");
  const [description, setDescription] = useState(stream?.description ?? "");
  const [transmitterURL, setTransmitterURL] = useState(
    stream?.transmitterURL ?? ""
  );
  const [authToken, setAuthToken] = useState("");
  const [deliveryMethod, setDeliveryMethod] = useState<"push" | "poll">(
    stream?.deliveryMethod ?? "push"
  );
  const [expectedIssuer, setExpectedIssuer] = useState(
    stream?.expectedIssuer ?? ""
  );
  const [expectedAudience, setExpectedAudience] = useState(
    stream ? stream.expectedAudience.join(" ") : ""
  );
  const [eventsRequested, setEventsRequested] = useState(
    stream ? stream.eventsRequested.join(" ") : ""
  );

  const values = {
    name: name.trim(),
    description: description.trim(),
    expectedIssuer: expectedIssuer.trim(),
    expectedAudience: expectedAudience.trim().split(/[\s,]+/).filter(Boolean),
    eventsRequested: eventsRequested.trim().split(/[\s,]+/).filter(Boolean),
  };
  const [initial] = useState(values);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    if (!name.trim()) {
      toast.error("Please enter a display name for the stream");
      return;
    }
    if (!isEdit && !transmitterURL.trim()) {
      toast.error("Please enter the transmitter URL");
      return;
    }

    try {
      if (isEdit && stream) {
        const data: UpdateSSFStreamRequest = changedFields(initial, values);
        // Blank token means "keep the current one"
        if (authToken.trim()) {
          data.authToken = authToken.trim();
        }
        await updateStream.mutateAsync({ streamId: stream.id, data });
        toast.success(`Stream "${name.trim()}" updated`);
      } else {
        await createStream.mutateAsync({
          name: name.trim(),
          description: description.trim() || undefined,
          transmitterURL: transmitterURL.trim(),
          authToken: authToken.trim() || undefined,
          expectedIssuer: expectedIssuer.trim() || undefined,
          expectedAudience: values.expectedAudience.length > 0
              ? values.expectedAudience
              : undefined,
          deliveryMethod,
          eventsRequested: values.eventsRequested.length > 0
              ? values.eventsRequested
              : undefined,
        });
        toast.success(`Stream "${name.trim()}" created`);
      }
      onOpenChange(false);
    } catch (error) {
      toast.error(
        ssfStreamErrorMessage(
          error,
          isEdit ? "Failed to update stream" : "Failed to create stream"
        )
      );
    }
  };

  return (
    <>
      <DialogHeader>
        <DialogTitle
          info={
            isEdit
              ? undefined
              : "Receive CAEP/RISC security events (session revocation, credential change, ...) from your identity provider via the Shared Signals Framework."
          }
        >
          {isEdit ? `Edit ${stream?.name}` : "Create SSF Stream"}
        </DialogTitle>
      </DialogHeader>

      <DialogForm
        onSubmit={handleSubmit}
        disabled={isPending}
        footer={
          <DialogSubmitFooter
            submitLabel={isEdit ? "Save Changes" : "Create Stream"}
            pendingLabel={isEdit ? "Saving..." : "Creating..."}
            isPending={isPending}
            onCancel={() => onOpenChange(false)}
          />
        }
      >
        <div className="grid gap-4 sm:grid-cols-2">
          <Field
            id="ssfName"
            label="Display Name"
          >
            <Input
              id="ssfName"
              placeholder="e.g. Okta security events"
              value={name}
              onChange={(e) => setName(e.target.value)}
            />
          </Field>
          <Field
            id="ssfDescription"
            label="Description (optional)"
          >
            <Input
              id="ssfDescription"
              value={description}
              onChange={(e) => setDescription(e.target.value)}
            />
          </Field>
          <Field
            id="ssfTransmitterURL"
            label="Transmitter URL"
            hint={
              isEdit
                ? "Can't be changed. Delete the stream and create a new one instead."
                : undefined
            }
            info={
              isEdit
                ? undefined
                : "Its configuration is discovered at <URL>/.well-known/ssf-configuration."
            }
          >
            <Input
              id="ssfTransmitterURL"
              placeholder="https://idp.example.com"
              value={transmitterURL}
              onChange={(e) => setTransmitterURL(e.target.value)}
              disabled={isEdit}
            />
          </Field>
          <Field
            id="ssfAuthToken"
            label={
              isEdit
                ? "Management API Token"
                : "Management API Token (optional)"
            }
            info="Bearer token for the transmitter's stream-management API, from your identity provider."
          >
            <Input
              id="ssfAuthToken"
              type="password"
              autoComplete="off"
              placeholder={isEdit ? "Leave blank to keep the current token" : ""}
              value={authToken}
              onChange={(e) => setAuthToken(e.target.value)}
              className="font-mono"
            />
          </Field>
          <Field
            id="ssfDeliveryMethod"
            label="Delivery Method"
            hint={isEdit ? "Can't be changed after creation." : undefined}
            info={
              deliveryMethod === "push"
                ? "The transmitter delivers events to a Strato endpoint."
                : "Strato periodically fetches events from the transmitter."
            }
          >
            <NativeSelect
              id="ssfDeliveryMethod"
              value={deliveryMethod}
              onChange={(e) =>
                setDeliveryMethod(e.target.value as "push" | "poll")
              }
              disabled={isEdit}
            >
              <option value="push">Push (RFC 8935)</option>
              <option value="poll">Poll (RFC 8936)</option>
            </NativeSelect>
          </Field>
          <Field
            id="ssfExpectedIssuer"
            label="Expected Issuer (optional)"
            info={
              <>
                The <code>iss</code> claim of received security event tokens.
              </>
            }
          >
            <Input
              id="ssfExpectedIssuer"
              placeholder="Defaults to the transmitter URL"
              value={expectedIssuer}
              onChange={(e) => setExpectedIssuer(e.target.value)}
            />
          </Field>
          <Field
            id="ssfExpectedAudience"
            label="Expected Audience (optional)"
            hint={
              <>
                Accepted <code>aud</code> values, separated by spaces.
              </>
            }
          >
            <Input
              id="ssfExpectedAudience"
              placeholder="https://strato.example.com"
              value={expectedAudience}
              onChange={(e) => setExpectedAudience(e.target.value)}
              className="font-mono"
            />
          </Field>
          <Field
            id="ssfEventsRequested"
            label="Requested Events (optional)"
            info="Event type URIs, separated by spaces. Leave blank for the transmitter's defaults."
          >
            <Input
              id="ssfEventsRequested"
              placeholder="https://schemas.openid.net/secevent/caep/event-type/session-revoked"
              value={eventsRequested}
              onChange={(e) => setEventsRequested(e.target.value)}
              className="font-mono"
            />
          </Field>
        </div>
      </DialogForm>
    </>
  );
}
