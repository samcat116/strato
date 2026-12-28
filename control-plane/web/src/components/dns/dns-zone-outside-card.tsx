"use client";

import { useState } from "react";
import { AlertTriangle } from "lucide-react";
import { toast } from "sonner";

import {
  Card,
  CardAction,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { Switch } from "@/components/ui/switch";
import { dnsApi, type DNSZone } from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import { useAuth } from "@/providers";
import { confirmAction } from "@/providers/confirmation-provider";

/**
 * Whether clients outside Strato's networks may resolve the zone. Everyone sees
 * it, and only a system administrator can change it.
 */
export function DNSZoneOutsideCard({
  zone,
  onChanged,
}: {
  zone: DNSZone;
  onChanged: () => void;
}) {
  const { user } = useAuth();
  const canManage = !!user?.isSystemAdmin;
  const [busy, setBusy] = useState(false);
  const enabled = zone.inboundEnabled;

  const toggle = async () => {
    if (enabled) {
      const confirmed = await confirmAction({
        title: "Stop resolving from outside",
        description: `Clients outside Strato's networks will no longer resolve names in ${zone.name}.`,
        confirmLabel: "Turn Off",
      });
      if (!confirmed) return;
    }
    setBusy(true);
    try {
      await dnsApi.setInbound(zone.id, !enabled);
      toast.success(
        enabled
          ? `${zone.name} no longer resolves from outside`
          : `${zone.name} can be resolved from outside`
      );
      onChanged();
    } catch (error) {
      toast.error(errorMessage(error, "Failed to change outside resolution"));
    } finally {
      setBusy(false);
    }
  };

  return (
    <Card>
      <CardHeader>
        <CardTitle
          className="text-lg font-semibold"
          info="When on, clients on your own network can look up these names through this deployment's DNS server, if it runs one. They get the VMs' private addresses. When off, only VMs on the networks below can look them up."
        >
          Resolve from Outside
        </CardTitle>
        {!canManage && (
          <CardDescription>
            A system administrator can change this.
          </CardDescription>
        )}
        <CardAction>
          <Switch
            checked={enabled}
            disabled={!canManage || busy}
            aria-label={`Resolve ${zone.name} from outside`}
            onClick={() => void toggle()}
          />
        </CardAction>
      </CardHeader>
      {zone.inboundWarning && (
        <CardContent>
          <p className="flex gap-2 text-sm text-warning">
            <AlertTriangle className="mt-0.5 size-4 shrink-0" />
            {zone.inboundWarning}
          </p>
        </CardContent>
      )}
    </Card>
  );
}
