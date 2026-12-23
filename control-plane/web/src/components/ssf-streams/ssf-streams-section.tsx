"use client";

import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { CopyableCode } from "@/components/ui/copyable-code";
import { formatDateTime } from "@/lib/format-time";

import { useState } from "react";
import {
  Activity,
  Pencil,
  Plus,
  Power,
  Radio,
  RefreshCw,
  ShieldCheck,
  Trash2,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { SSFStreamDialog } from "./ssf-stream-dialog";
import {
  useSSFStreams,
  useUpdateSSFStream,
  useDeleteSSFStream,
  useRegisterSSFStream,
  useVerifySSFStream,
  useSSFStreamStatus,
  usePollSSFStream,
  ssfStreamErrorMessage,
} from "@/lib/hooks/use-ssf-streams";
import { confirmAction } from "@/providers/confirmation-provider";
import { toast } from "sonner";
import type { RegisterSSFStreamResponse, SSFStream } from "@/types/api";

interface SSFStreamsSectionProps {
  orgId: string;
  canManage: boolean;
}

export function SSFStreamsSection({ orgId, canManage }: SSFStreamsSectionProps) {
  const [dialogOpen, setDialogOpen] = useState(false);
  const [editTarget, setEditTarget] = useState<SSFStream | null>(null);
  const [registration, setRegistration] =
    useState<RegisterSSFStreamResponse | null>(null);
  const { data: streams = [], isLoading } = useSSFStreams(orgId);
  const updateStream = useUpdateSSFStream(orgId);
  const deleteStream = useDeleteSSFStream(orgId);
  const registerStream = useRegisterSSFStream(orgId);
  const verifyStream = useVerifySSFStream(orgId);
  const streamStatus = useSSFStreamStatus(orgId);
  const pollStream = usePollSSFStream(orgId);
  const [pendingAction, setPendingAction] = useState<{
    id: string;
    action: "toggle" | "register" | "verify" | "status" | "poll";
  } | null>(null);

  const isPending = (stream: SSFStream, action: string) =>
    pendingAction?.id === stream.id && pendingAction.action === action;

  const handleToggleEnabled = async (stream: SSFStream) => {
    setPendingAction({ id: stream.id, action: "toggle" });
    try {
      await updateStream.mutateAsync({
        streamId: stream.id,
        data: { enabled: !stream.enabled },
      });
      toast.success(
        `Stream "${stream.name}" ${stream.enabled ? "disabled" : "enabled"}`
      );
    } catch (error) {
      toast.error(ssfStreamErrorMessage(error, "Failed to update stream"));
    } finally {
      setPendingAction(null);
    }
  };

  const handleRegister = async (stream: SSFStream) => {
    setPendingAction({ id: stream.id, action: "register" });
    try {
      const result = await registerStream.mutateAsync(stream.id);
      if (result.pushToken) {
        setRegistration(result);
      } else {
        toast.success(`Stream "${stream.name}" registered at the transmitter`);
      }
    } catch (error) {
      toast.error(ssfStreamErrorMessage(error, "Failed to register stream"));
    } finally {
      setPendingAction(null);
    }
  };

  const handleVerify = async (stream: SSFStream) => {
    setPendingAction({ id: stream.id, action: "verify" });
    try {
      await verifyStream.mutateAsync(stream.id);
      toast.success(
        "Verification requested — the transmitter will send a verification event"
      );
    } catch (error) {
      toast.error(ssfStreamErrorMessage(error, "Failed to request verification"));
    } finally {
      setPendingAction(null);
    }
  };

  const handleStatus = async (stream: SSFStream) => {
    setPendingAction({ id: stream.id, action: "status" });
    try {
      const status = await streamStatus.mutateAsync(stream.id);
      const reason = status.reason ? ` (${status.reason})` : "";
      toast.info(`Transmitter reports stream status: ${status.status}${reason}`);
    } catch (error) {
      toast.error(ssfStreamErrorMessage(error, "Failed to fetch stream status"));
    } finally {
      setPendingAction(null);
    }
  };

  const handlePoll = async (stream: SSFStream) => {
    setPendingAction({ id: stream.id, action: "poll" });
    try {
      const result = await pollStream.mutateAsync(stream.id);
      const failed = result.failed > 0 ? `, ${result.failed} failed` : "";
      const more = result.moreAvailable ? " — more available" : "";
      toast.success(`Processed ${result.processed} event(s)${failed}${more}`);
    } catch (error) {
      toast.error(ssfStreamErrorMessage(error, "Failed to poll stream"));
    } finally {
      setPendingAction(null);
    }
  };

  const handleDelete = async (stream: SSFStream) => {
    const confirmed = await confirmAction({
      title: `Delete ${stream.name}?`,
      description:
        "The stream is also deleted at the transmitter, and security events from it will no longer be received or acted on. This can't be undone.",
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    try {
      await deleteStream.mutateAsync(stream.id);
      toast.success(`Stream "${stream.name}" deleted`);
    } catch (error) {
      toast.error(ssfStreamErrorMessage(error, "Failed to delete stream"));
    }
  };

  const openCreate = () => {
    setEditTarget(null);
    setDialogOpen(true);
  };

  const openEdit = (stream: SSFStream) => {
    setEditTarget(stream);
    setDialogOpen(true);
  };

  return (
    <Card className="bg-card border-border">
      <CardHeader className="flex flex-row items-center justify-between space-y-0">
        <CardTitle className="text-lg font-semibold text-foreground">
          Security Event Streams (SSF)
        </CardTitle>
        {canManage && (
          <Button
            size="sm"
            className="bg-primary hover:bg-primary/90"
            onClick={openCreate}
          >
            <Plus className="h-4 w-4" />
            Create Stream
          </Button>
        )}
      </CardHeader>
      <CardContent>
        <p className="text-sm text-muted-foreground mb-4">
          Shared Signals Framework receiver streams consume CAEP/RISC security
          events from your identity provider — e.g. revoking a member&apos;s
          Strato sessions when their IdP session is revoked or their account is
          disabled. After creating a stream, register it at the transmitter to
          start receiving events.
        </p>

        <ResourceTable
          columns={[
            "Name",
            "Transmitter",
            "Delivery",
            "Status",
            "Last Event",
          ]}
          isLoading={isLoading}
          isEmpty={streams.length === 0}
          emptyMessage={
            canManage
              ? "No SSF streams configured. Add one to receive security events from your identity provider."
              : "No SSF streams configured."
          }
          hasActions={canManage}
        >
          {streams.map((stream) => (
            <TableRow key={stream.id}>
              <TableCell>
                <span className="font-medium text-foreground">
                  {stream.name}
                </span>
              </TableCell>
              <TableCell className="text-foreground/80 font-mono text-sm max-w-48 truncate">
                {stream.transmitterURL}
              </TableCell>
              <TableCell>
                <Badge className="bg-muted text-foreground/80 border-transparent">
                  {stream.deliveryMethod === "push" ? "Push" : "Poll"}
                </Badge>
              </TableCell>
              <TableCell>
                <div className="flex flex-wrap items-center gap-1">
                  {!stream.enabled ? (
                    <Badge className="bg-muted text-foreground/80 border-transparent">
                      Disabled
                    </Badge>
                  ) : !stream.registered ? (
                    <Badge className="bg-warning/10 text-warning border-transparent">
                      Not registered
                    </Badge>
                  ) : stream.verifiedAt ? (
                    <Badge className="bg-success/10 text-success border-transparent">
                      Verified
                    </Badge>
                  ) : (
                    <Badge className="bg-info/10 text-info border-transparent">
                      Registered
                    </Badge>
                  )}
                  {stream.lastError && (
                    <Badge
                      className="bg-destructive/10 text-destructive border-transparent"
                      title={stream.lastError}
                    >
                      Error
                    </Badge>
                  )}
                </div>
              </TableCell>
              <TableCell className="text-muted-foreground text-sm">
                {stream.lastEventAt
                  ? formatDateTime(stream.lastEventAt)
                  : "—"}
              </TableCell>
              {canManage && (
                <TableCell className="text-right">
                  <div className="flex items-center justify-end gap-1">
                    {!stream.registered && stream.enabled && (
                      <RowAction
                        icon={Radio}
                        label={`Register ${stream.name} at the transmitter`}
                        title="Register at transmitter"
                        onClick={() => handleRegister(stream)}
                        busy={isPending(stream, "register")}
                      />
                    )}
                    {stream.registered && (
                      <>
                        <RowAction
                          icon={ShieldCheck}
                          label={`Request verification for ${stream.name}`}
                          title="Request verification event"
                          onClick={() => handleVerify(stream)}
                          busy={isPending(stream, "verify")}
                        />
                        <RowAction
                          icon={Activity}
                          label={`Check transmitter status of ${stream.name}`}
                          title="Check transmitter status"
                          onClick={() => handleStatus(stream)}
                          busy={isPending(stream, "status")}
                        />
                      </>
                    )}
                    {stream.registered &&
                      stream.enabled &&
                      stream.deliveryMethod === "poll" && (
                        <RowAction
                          icon={RefreshCw}
                          label={`Poll ${stream.name} now`}
                          title="Poll now"
                          onClick={() => handlePoll(stream)}
                          busy={isPending(stream, "poll")}
                        />
                      )}
                    <RowAction
                      icon={Power}
                      label={
                        stream.enabled
                          ? `Disable ${stream.name}`
                          : `Enable ${stream.name}`
                      }
                      title={stream.enabled ? "Disable" : "Enable"}
                      onClick={() => handleToggleEnabled(stream)}
                      busy={isPending(stream, "toggle")}
                    />
                    <RowAction
                      icon={Pencil}
                      label={`Edit ${stream.name}`}
                      title="Edit"
                      onClick={() => openEdit(stream)}
                    />
                    <RowAction
                      icon={Trash2}
                      label={`Delete ${stream.name}`}
                      title="Delete"
                      onClick={() => handleDelete(stream)}
                      busy={deleteStream.isPending && deleteStream.variables === stream.id}
                      destructive
                    />
                  </div>
                </TableCell>
              )}
            </TableRow>
          ))}
        </ResourceTable>
      </CardContent>

      {canManage && (
        <SSFStreamDialog
          orgId={orgId}
          open={dialogOpen}
          onOpenChange={setDialogOpen}
          stream={editTarget}
        />
      )}

      {/* One-time push token reveal after registration */}
      <PushTokenDialog
        registration={registration}
        onClose={() => setRegistration(null)}
      />
    </Card>
  );
}

function PushTokenDialog({
  registration,
  onClose,
}: {
  registration: RegisterSSFStreamResponse | null;
  onClose: () => void;
}) {
  return (
    <Dialog
      open={!!registration}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <DialogContent className="bg-card border-border text-foreground">
        <DialogHeader>
          <DialogTitle>Stream Registered</DialogTitle>
          <DialogDescription className="text-muted-foreground">
            Copy the delivery token now — it won&apos;t be shown again
          </DialogDescription>
        </DialogHeader>

        <div className="space-y-4 py-4">
          {registration?.stream.pushEndpoint && (
            <CopyableCode
              label="Push delivery endpoint"
              value={registration.stream.pushEndpoint}
              copyLabel="Copy endpoint"
              toastMessage="Endpoint copied to clipboard"
            />
          )}

          {registration?.pushToken && (
            <CopyableCode
              label="Delivery bearer token"
              value={registration.pushToken}
              copyLabel="Copy token"
              toastMessage="Token copied to clipboard"
            />
          )}

          <div className="p-4 bg-info/10 rounded-lg border border-info/30">
            <p className="text-sm text-info">
              <strong>Important:</strong> Configure the endpoint and token in
              your identity provider&apos;s SSF transmitter now. The
              transmitter authenticates its deliveries with this bearer token,
              which cannot be retrieved again after you close this dialog.
            </p>
          </div>

          <DialogFooter>
            <Button className="bg-primary hover:bg-primary/90" onClick={onClose}>
              Done
            </Button>
          </DialogFooter>
        </div>
      </DialogContent>
    </Dialog>
  );
}
