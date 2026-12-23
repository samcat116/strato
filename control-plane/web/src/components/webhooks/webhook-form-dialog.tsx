"use client";

import { useState } from "react";
import { CheckboxField } from "@/components/ui/checkbox-field";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { DialogForm } from "@/components/ui/dialog-form";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import {
  useCreateWebhook,
  useUpdateWebhook,
  webhookErrorMessage,
} from "@/lib/hooks/use-webhooks";
import { WEBHOOK_EVENT_TYPES } from "./event-catalog";
import { toast } from "sonner";
import type { Project } from "@/lib/api/projects";
import type { WebhookSubscription, WebhookWithSecret } from "@/types/api";

const ORG_SCOPE = "__organization__";

interface WebhookFormDialogProps {
  orgId: string;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  /** When set, the dialog edits this subscription instead of creating one. */
  webhook?: WebhookSubscription | null;
  /** Org projects offered as an optional scope on create. */
  projects: Project[];
  /** Called with the one-time signing secret after a successful create. */
  onCreated: (result: WebhookWithSecret) => void;
}

export function WebhookFormDialog({
  orgId,
  open,
  onOpenChange,
  webhook,
  projects,
  onCreated,
}: WebhookFormDialogProps) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent size="xl">
        {/* Radix unmounts the content when closed, so the form below mounts
            fresh on every open and its useState initializers do the prefill. */}
        <WebhookForm
          key={webhook?.id ?? "create"}
          orgId={orgId}
          webhook={webhook}
          projects={projects}
          onOpenChange={onOpenChange}
          onCreated={onCreated}
        />
      </DialogContent>
    </Dialog>
  );
}

function WebhookForm({
  orgId,
  webhook,
  projects,
  onOpenChange,
  onCreated,
}: {
  orgId: string;
  webhook?: WebhookSubscription | null;
  projects: Project[];
  onOpenChange: (open: boolean) => void;
  onCreated: (result: WebhookWithSecret) => void;
}) {
  const isEdit = !!webhook;
  const createWebhook = useCreateWebhook(orgId);
  const updateWebhook = useUpdateWebhook(orgId);
  const isPending = createWebhook.isPending || updateWebhook.isPending;

  const [name, setName] = useState(webhook?.name ?? "");
  const [url, setUrl] = useState(webhook?.url ?? "");
  const [projectId, setProjectId] = useState<string>(
    webhook?.projectId ?? ORG_SCOPE
  );
  const [isActive, setIsActive] = useState(webhook?.isActive ?? true);
  const [selectedEvents, setSelectedEvents] = useState<Set<string>>(
    () => new Set(webhook?.eventTypes ?? [])
  );

  const scopedProject = webhook?.projectId
    ? projects.find((p) => p.id === webhook.projectId)
    : null;

  const toggleEvent = (type: string) => {
    setSelectedEvents((prev) => {
      const next = new Set(prev);
      if (next.has(type)) next.delete(type);
      else next.add(type);
      return next;
    });
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    const trimmedName = name.trim();
    const trimmedUrl = url.trim();
    if (!trimmedName) {
      toast.error("Please enter a name for the webhook");
      return;
    }
    if (!trimmedUrl) {
      toast.error("Please enter the endpoint URL");
      return;
    }

    const eventTypes = WEBHOOK_EVENT_TYPES.map((e) => e.type).filter((t) =>
      selectedEvents.has(t)
    );

    try {
      if (isEdit && webhook) {
        await updateWebhook.mutateAsync({
          webhookId: webhook.id,
          data: {
            name: trimmedName,
            url: trimmedUrl,
            eventTypes,
            isActive,
          },
        });
        toast.success(`Webhook "${trimmedName}" updated`);
        onOpenChange(false);
      } else {
        const result = await createWebhook.mutateAsync({
          name: trimmedName,
          url: trimmedUrl,
          projectId: projectId === ORG_SCOPE ? undefined : projectId,
          eventTypes: eventTypes.length > 0 ? eventTypes : undefined,
        });
        toast.success(`Webhook "${trimmedName}" created`);
        onOpenChange(false);
        // Hand the one-time signing secret to the parent for display.
        onCreated(result);
      }
    } catch (error) {
      toast.error(
        webhookErrorMessage(
          error,
          isEdit ? "Failed to update webhook" : "Failed to create webhook"
        )
      );
    }
  };

  return (
    <>
      <DialogHeader>
        <DialogTitle>
          {isEdit ? `Edit ${webhook?.name}` : "Create Webhook"}
        </DialogTitle>
        <DialogDescription>
          {isEdit
            ? "Update the endpoint configuration for this webhook"
            : "Receive signed HTTP POST notifications when events happen in this organization"}
        </DialogDescription>
      </DialogHeader>

      <DialogForm
        onSubmit={handleSubmit}
        disabled={isPending}
        footer={
          <DialogSubmitFooter
            submitLabel={isEdit ? "Save Changes" : "Create Webhook"}
            pendingLabel={isEdit ? "Saving..." : "Creating..."}
            isPending={isPending}
            onCancel={() => onOpenChange(false)}
          />
        }
      >
        <div className="grid gap-4 sm:grid-cols-2">
          <Field
            id="webhookName"
            label="Name"
          >
            <Input
              id="webhookName"
              autoFocus
              placeholder="e.g. Ops Slack notifier"
              value={name}
              onChange={(e) => setName(e.target.value)}
            />
          </Field>
          <Field
            id="webhookScope"
            label="Scope"
            hint={isEdit ? "The scope can't change after creation." : undefined}
          >
            {isEdit ? (
              <Input
                id="webhookScope"
                value={
                  webhook?.projectId
                    ? `Project: ${scopedProject?.name ?? webhook.projectId}`
                    : "Entire organization"
                }
                disabled
              />
            ) : (
              <NativeSelect
                id="webhookScope"
                value={projectId}
                onChange={(e) => setProjectId(e.target.value)}
              >
                <option value={ORG_SCOPE}>Entire organization</option>
                {projects.map((project) => (
                  <option key={project.id} value={project.id}>
                    {project.name}
                  </option>
                ))}
              </NativeSelect>
            )}
          </Field>
        </div>
        <Field
          id="webhookUrl"
          label="Endpoint URL"
          hint="Events are POSTed to this URL as JSON, signed with the webhook's secret."
        >
          <Input
            id="webhookUrl"
            placeholder="https://example.com/hooks/strato"
            value={url}
            onChange={(e) => setUrl(e.target.value)}
            className="font-mono"
          />
        </Field>
        <fieldset className="space-y-2">
          <legend className="text-sm font-medium">Event Types</legend>
          <p className="text-xs text-muted-foreground">
            Leave all unchecked to subscribe to every event type.
          </p>
          <div className="grid gap-x-4 gap-y-3 rounded-md border border-border p-4 sm:grid-cols-3">
            {WEBHOOK_EVENT_TYPES.map((event) => (
              <CheckboxField
                key={event.type}
                id={`webhookEvent-${event.type}`}
                label={
                  <span>
                    {event.label}{" "}
                    <span className="font-mono text-xs font-normal text-muted-foreground">
                      {event.type}
                    </span>
                  </span>
                }
                hint={event.description}
                checked={selectedEvents.has(event.type)}
                onCheckedChange={() => toggleEvent(event.type)}
              />
            ))}
          </div>
        </fieldset>
        {isEdit && (
          <CheckboxField
            id="webhookActive"
            label="Active"
            hint={
              webhook?.disabledReason && !isActive ? (
                <span className="text-warning">
                  Automatically disabled: {webhook.disabledReason}. Re-enable
                  once the endpoint is fixed.
                </span>
              ) : undefined
            }
            checked={isActive}
            onCheckedChange={setIsActive}
          />
        )}
      </DialogForm>
    </>
  );
}
