"use client";

import { useState } from "react";
import { ChevronDown, ChevronRight, Loader2, RotateCw, Send } from "lucide-react";
import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { CodeBlock } from "@/components/ui/copyable-code";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { formatDetailedDateTime } from "@/lib/format-time";
import {
  useRedeliverWebhookDelivery,
  useSendTestWebhook,
  useWebhookDeliveries,
  webhookErrorMessage,
} from "@/lib/hooks/use-webhooks";
import { toast } from "sonner";
import type { WebhookDelivery, WebhookSubscription } from "@/types/api";

interface WebhookDeliveriesDialogProps {
  orgId: string;
  /** The subscription whose deliveries to show; null keeps the dialog closed. */
  webhook: WebhookSubscription | null;
  canManage: boolean;
  onClose: () => void;
}

function statusBadgeClass(status: WebhookDelivery["status"]): string {
  switch (status) {
    case "succeeded":
      return "bg-success/15 text-success border-transparent";
    case "dead":
      return "bg-destructive/15 text-destructive border-transparent";
    case "dropped":
      return "bg-warning/15 text-warning border-transparent";
    default:
      return "bg-warning/15 text-warning border-transparent";
  }
}

function prettyPayload(payload: string): string {
  try {
    return JSON.stringify(JSON.parse(payload), null, 2);
  } catch {
    return payload;
  }
}

export function WebhookDeliveriesDialog({
  orgId,
  webhook,
  canManage,
  onClose,
}: WebhookDeliveriesDialogProps) {
  const [expandedId, setExpandedId] = useState<string | null>(null);
  const [redeliveringId, setRedeliveringId] = useState<string | null>(null);

  const { data: deliveries = [], isLoading } = useWebhookDeliveries(
    orgId,
    webhook?.id,
    !!webhook
  );
  const redeliver = useRedeliverWebhookDelivery(orgId);
  const sendTest = useSendTestWebhook(orgId);

  const handleRedeliver = async (delivery: WebhookDelivery) => {
    if (!webhook) return;
    setRedeliveringId(delivery.id);
    try {
      await redeliver.mutateAsync({
        webhookId: webhook.id,
        deliveryId: delivery.id,
      });
      toast.success("Redelivery enqueued");
    } catch (error) {
      toast.error(webhookErrorMessage(error, "Failed to redeliver"));
    } finally {
      setRedeliveringId(null);
    }
  };

  const handleSendTest = async () => {
    if (!webhook) return;
    try {
      await sendTest.mutateAsync(webhook.id);
      toast.success("Test event enqueued");
    } catch (error) {
      toast.error(webhookErrorMessage(error, "Failed to send test event"));
    }
  };

  return (
    <Dialog
      open={!!webhook}
      onOpenChange={(open) => {
        if (!open) {
          setExpandedId(null);
          onClose();
        }
      }}
    >
      <DialogContent className="bg-card border-border text-foreground sm:max-w-4xl max-h-[85vh] overflow-y-auto">
        <DialogHeader>
          <DialogTitle>Deliveries — {webhook?.name}</DialogTitle>
          <DialogDescription className="text-muted-foreground">
            Recent delivery records, most recently updated first. Pending
            deliveries retry automatically; this list refreshes every few
            seconds.
          </DialogDescription>
        </DialogHeader>

        {canManage && (
          <div className="flex justify-end">
            <Button
              size="sm"
              variant="outline"
              className="border-input"
              onClick={handleSendTest}
              disabled={!webhook?.isActive || sendTest.isPending}
              title={
                webhook?.isActive
                  ? "Enqueue a webhook.test delivery"
                  : "Enable the webhook to send a test event"
              }
            >
              {sendTest.isPending ? (
                <Loader2 className="h-4 w-4 animate-spin" />
              ) : (
                <Send className="h-4 w-4" />
              )}
              Send Test Event
            </Button>
          </div>
        )}

        <ResourceTable
          columns={[
            { label: "Payload", hidden: true },
            "Enqueued",
            "Event",
            "Status",
            "Attempts",
            "HTTP",
            "Error",
          ]}
          isLoading={isLoading}
          isEmpty={deliveries.length === 0}
          emptyMessage={
            canManage && webhook?.isActive
              ? "No deliveries yet. Send a test event to try it."
              : "No deliveries yet."
          }
          hasActions={canManage}
        >
          {deliveries.map((delivery) => {
            const expanded = expandedId === delivery.id;
            const columns = canManage ? 8 : 7;
            return (
              <DeliveryRows
                key={delivery.id}
                delivery={delivery}
                expanded={expanded}
                columns={columns}
                canManage={canManage}
                webhookActive={!!webhook?.isActive}
                redelivering={redeliveringId === delivery.id}
                onToggle={() =>
                  setExpandedId(expanded ? null : delivery.id)
                }
                onRedeliver={() => handleRedeliver(delivery)}
              />
            );
          })}
        </ResourceTable>
      </DialogContent>
    </Dialog>
  );
}

function DeliveryRows({
  delivery,
  expanded,
  columns,
  canManage,
  webhookActive,
  redelivering,
  onToggle,
  onRedeliver,
}: {
  delivery: WebhookDelivery;
  expanded: boolean;
  columns: number;
  canManage: boolean;
  webhookActive: boolean;
  redelivering: boolean;
  onToggle: () => void;
  onRedeliver: () => void;
}) {
  const canRedeliver =
    canManage && webhookActive && delivery.status !== "pending";
  return (
    <>
      <TableRow>
        <TableCell className="pr-0">
          <RowAction
            icon={expanded ? ChevronDown : ChevronRight}
            label={expanded ? "Hide payload" : "Show payload"}
            title={expanded ? "Hide payload" : "Show payload"}
            onClick={onToggle}
          />
        </TableCell>
        <TableCell className="text-muted-foreground text-sm whitespace-nowrap">
          {formatDetailedDateTime(delivery.createdAt)}
        </TableCell>
        <TableCell className="font-mono text-sm text-foreground">
          {delivery.eventType}
        </TableCell>
        <TableCell>
          <Badge
            className={statusBadgeClass(delivery.status)}
            title={
              delivery.status === "pending" && delivery.nextAttemptAt
                ? `Next attempt ${formatDetailedDateTime(delivery.nextAttemptAt)}`
                : delivery.status === "dropped"
                  ? (delivery.lastError ??
                    "Dropped to enforce this subscription's pending-delivery ceiling")
                : delivery.status === "succeeded" && delivery.deliveredAt
                  ? `Delivered ${formatDetailedDateTime(delivery.deliveredAt)}`
                  : undefined
            }
          >
            {delivery.status}
          </Badge>
        </TableCell>
        <TableCell className="text-muted-foreground text-sm">
          {delivery.attempts}
        </TableCell>
        <TableCell className="text-muted-foreground text-sm font-mono">
          {delivery.responseStatus ?? "—"}
        </TableCell>
        <TableCell
          className="text-muted-foreground text-sm max-w-48 truncate"
          title={delivery.lastError ?? undefined}
        >
          {delivery.lastError ?? "—"}
        </TableCell>
        {canManage && (
          <TableCell className="text-right">
            <RowAction
              icon={RotateCw}
              label="Redeliver this event"
              title={
                delivery.status === "pending"
                  ? "Still pending — retries happen automatically"
                  : !webhookActive
                    ? "Enable the webhook to redeliver"
                    : delivery.status === "dropped"
                      ? "Re-enqueue this dropped event"
                    : "Redeliver"
              }
              onClick={onRedeliver}
              disabled={!canRedeliver}
              busy={redelivering}
            />
          </TableCell>
        )}
      </TableRow>
      {expanded && (
        <TableRow className="hover:bg-transparent">
          <TableCell colSpan={columns} className="bg-background">
            <div className="space-y-1 py-1">
              <p className="text-xs text-muted-foreground">
                Payload (event <span className="font-mono">{delivery.eventId}</span>)
              </p>
              <CodeBlock className="max-h-64 overflow-auto p-3 text-xs">
                {prettyPayload(delivery.payload)}
              </CodeBlock>
            </div>
          </TableCell>
        </TableRow>
      )}
    </>
  );
}
