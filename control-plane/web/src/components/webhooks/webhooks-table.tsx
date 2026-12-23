"use client";

import {
  AlertTriangle,
  History,
  KeyRound,
  Pencil,
  Send,
  Trash2,
} from "lucide-react";
import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { formatDateTime } from "@/lib/format-time";
import { webhookEventLabel } from "./event-catalog";
import type { Project } from "@/lib/api/projects";
import type { WebhookSubscription } from "@/types/api";

interface WebhooksTableProps {
  webhooks: WebhookSubscription[];
  isLoading: boolean;
  canManage: boolean;
  /** Org projects, used to resolve project-scoped subscriptions to a name. */
  projects: Project[];
  /** Webhook id with a test send in flight, if any. */
  testingId?: string | null;
  onSendTest: (webhook: WebhookSubscription) => void;
  onViewDeliveries: (webhook: WebhookSubscription) => void;
  onEdit: (webhook: WebhookSubscription) => void;
  onRotateSecret: (webhook: WebhookSubscription) => void;
  onDelete: (webhook: WebhookSubscription) => void;
}

const MAX_EVENT_BADGES = 3;

function scopeLabel(
  webhook: WebhookSubscription,
  projects: Project[]
): { text: string; title?: string } {
  if (!webhook.projectId) return { text: "Organization" };
  const project = projects.find((p) => p.id === webhook.projectId);
  if (project) return { text: project.name, title: webhook.projectId };
  return { text: `${webhook.projectId.slice(0, 8)}…`, title: webhook.projectId };
}

export function WebhooksTable({
  webhooks,
  isLoading,
  canManage,
  projects,
  testingId,
  onSendTest,
  onViewDeliveries,
  onEdit,
  onRotateSecret,
  onDelete,
}: WebhooksTableProps) {
  return (
    <ResourceTable
      columns={["Name", "URL", "Events", "Scope", "Status"]}
      isLoading={isLoading}
      isEmpty={webhooks.length === 0}
      emptyMessage={
        canManage
          ? "No webhooks configured. Create one to receive event notifications over HTTP."
          : "No webhooks configured."
      }
      hasActions
    >
      {webhooks.map((webhook) => {
        const scope = scopeLabel(webhook, projects);
        const shownEvents = webhook.eventTypes.slice(0, MAX_EVENT_BADGES);
        const extraEvents = webhook.eventTypes.length - shownEvents.length;
        return (
          <TableRow key={webhook.id}>
            <TableCell>
              <span className="font-medium text-foreground">
                {webhook.name}
              </span>
            </TableCell>
            <TableCell
              className="text-foreground/80 font-mono text-sm max-w-48 truncate"
              title={webhook.url}
            >
              {webhook.url}
            </TableCell>
            <TableCell>
              <div className="flex flex-wrap items-center gap-1">
                {webhook.eventTypes.length === 0 ? (
                  <Badge className="bg-muted text-foreground/80 border-transparent">
                    All events
                  </Badge>
                ) : (
                  <>
                    {shownEvents.map((type) => (
                      <Badge
                        key={type}
                        className="bg-muted text-foreground/80 border-transparent"
                        title={type}
                      >
                        {webhookEventLabel(type)}
                      </Badge>
                    ))}
                    {extraEvents > 0 && (
                      <Badge
                        className="bg-muted text-foreground/80 border-transparent"
                        title={webhook.eventTypes
                          .slice(MAX_EVENT_BADGES)
                          .map(webhookEventLabel)
                          .join(", ")}
                      >
                        +{extraEvents} more
                      </Badge>
                    )}
                  </>
                )}
              </div>
            </TableCell>
            <TableCell
              className="text-foreground/80 text-sm max-w-32 truncate"
              title={scope.title}
            >
              {scope.text}
            </TableCell>
            <TableCell>
              <div className="flex flex-col gap-1">
                <div className="flex flex-wrap items-center gap-1">
                  {webhook.isActive ? (
                    <Badge className="bg-success/10 text-success border-transparent">
                      Active
                    </Badge>
                  ) : (
                    <Badge className="bg-muted text-foreground/80 border-transparent">
                      Disabled
                    </Badge>
                  )}
                  {webhook.isActive && webhook.failingSince && (
                    <Badge
                      className="bg-warning/15 text-warning border-transparent gap-1"
                      title={`Deliveries have been failing since ${formatDateTime(
                        webhook.failingSince
                      )}`}
                    >
                      <AlertTriangle className="h-3 w-3" />
                      Failing
                    </Badge>
                  )}
                </div>
                {webhook.disabledReason && (
                  <span
                    className="flex items-start gap-1 text-xs text-warning max-w-56"
                    title={webhook.disabledReason}
                  >
                    <AlertTriangle className="h-3.5 w-3.5 mt-0.5 shrink-0" />
                    <span className="line-clamp-2">
                      {webhook.disabledReason}
                    </span>
                  </span>
                )}
              </div>
            </TableCell>
            <TableCell className="text-right">
              <div className="flex items-center justify-end gap-1">
                {canManage && (
                  <RowAction
                    icon={Send}
                    label={`Send a test event to ${webhook.name}`}
                    title={
                      webhook.isActive
                        ? "Send test event"
                        : "Enable the webhook to send a test event"
                    }
                    onClick={() => onSendTest(webhook)}
                    disabled={!webhook.isActive}
                    busy={testingId === webhook.id}
                  />
                )}
                {/* Reading the history needs only `webhook:read`, which
                    showing this table already required. */}
                <RowAction
                  icon={History}
                  label={`View deliveries for ${webhook.name}`}
                  title="View deliveries"
                  onClick={() => onViewDeliveries(webhook)}
                />
                {canManage && (
                  <>
                    <RowAction
                      icon={Pencil}
                      label={`Edit ${webhook.name}`}
                      title="Edit"
                      onClick={() => onEdit(webhook)}
                    />
                    <RowAction
                      icon={KeyRound}
                      label={`Rotate signing secret for ${webhook.name}`}
                      title="Rotate signing secret"
                      onClick={() => onRotateSecret(webhook)}
                    />
                    <RowAction
                      icon={Trash2}
                      label={`Delete ${webhook.name}`}
                      title="Delete"
                      onClick={() => onDelete(webhook)}
                      destructive
                    />
                  </>
                )}
              </div>
            </TableCell>
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
