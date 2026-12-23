"use client";

import { useState } from "react";
import { Link2, Star, StarOff, Unlink } from "lucide-react";

import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  Card,
  CardAction,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { NativeSelect } from "@/components/ui/native-select";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { networksApi } from "@/lib/api/networks";
import { dnsApi, type DNSZone } from "@/lib/api/platform-services";
import { useNetworks, usePermissions, useWorkMutation } from "@/lib/hooks";
import { confirmAction } from "@/providers/confirmation-provider";
import type { Network } from "@/types/api";

function AttachNetworkDialog({
  zone,
  networks,
  onClose,
  onSaved,
}: {
  zone: DNSZone;
  networks: Network[];
  onClose: () => void;
  onSaved: () => void;
}) {
  const [networkId, setNetworkId] = useState("");
  const [primary, setPrimary] = useState(false);

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="Attach Network"
      description={`Let VMs on a network resolve names in ${zone.name}.`}
      submitLabel="Attach Network"
      pendingLabel="Attaching…"
      disabled={!networkId}
      onSubmit={async () => {
        await dnsApi.attachNetwork(zone.id, networkId, primary);
        onSaved();
      }}
      successMessage="Network attached"
      errorFallback="Failed to attach network"
    >
      <Field id="zone-network" label="Network">
        <NativeSelect
          id="zone-network"
          value={networkId}
          onChange={(event) => setNetworkId(event.target.value)}
          required
        >
          <option value="">Select a network</option>
          {networks.map((network) => (
            <option key={network.id} value={network.id}>
              {network.name}
            </option>
          ))}
        </NativeSelect>
      </Field>
      <label className="flex items-start gap-2 text-sm">
        <input
          type="checkbox"
          className="mt-0.5"
          checked={primary}
          onChange={(event) => setPrimary(event.target.checked)}
        />
        <span>
          Make this the network&apos;s primary zone
          <span className="block text-xs text-muted-foreground">
            VMs on the network get a name in this zone automatically, in place
            of any primary zone it has now.
          </span>
        </span>
      </label>
    </FormDialog>
  );
}

/** Which networks resolve a zone, and which register their VMs in it. */
export function DNSZoneNetworksCard({
  zone,
  onChanged,
}: {
  zone: DNSZone;
  onChanged: () => void;
}) {
  const [attaching, setAttaching] = useState(false);
  const networksQuery = useNetworks(zone.projectId);
  const { data: networks = [] } = networksQuery;
  const attachedIds = new Set(zone.networks.map((item) => item.networkId));
  const available = networks.filter(
    (network) => network.id && !attachedIds.has(network.id)
  );

  const zoneNode = { type: "dns_zone" as const, id: zone.id };
  const { permissions } = usePermissions([
    { key: "attach", action: "dns:attach", node: zoneNode },
    { key: "detach", action: "dns:detach", node: zoneNode },
    ...zone.networks.map((item) => ({
      key: `network:${item.networkId}`,
      action: "network:update",
      node: { type: "network" as const, id: item.networkId },
    })),
  ]);
  const mutation = useWorkMutation({
    onSuccess: onChanged,
    successMessage: "Network attachment updated",
  });

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-lg font-semibold">
          Networks ({zone.networks.length})
        </CardTitle>
        <CardDescription>
          VMs on these networks can resolve the zone. A network&apos;s primary
          zone also gets a record for each of its VMs.
        </CardDescription>
        {permissions.attach && (
          <CardAction>
            <Button variant="outline" onClick={() => setAttaching(true)}>
              <Link2 />
              Attach Network
            </Button>
          </CardAction>
        )}
      </CardHeader>
      <CardContent className="space-y-4">
        <QueryErrorNotice
          resource="networks"
          error={networksQuery.error}
          hasData={networksQuery.data !== undefined}
          onRetry={() => void networksQuery.refetch()}
        />
        <ResourceTable
          columns={["Network", "Role"]}
          isLoading={false}
          isEmpty={zone.networks.length === 0}
          emptyMessage="No networks attached, so nothing can resolve this zone yet."
        >
          {zone.networks.map((attachment) => {
            const { networkId, networkName, isPrimary } = attachment;
            const canUpdate = permissions[`network:${networkId}`];
            return (
              <TableRow key={networkId}>
                <TableCell>
                  <p className="font-medium">{networkName}</p>
                  {attachment.zoneResolutionWarning && (
                    <p className="max-w-xl text-xs whitespace-normal text-warning">
                      {attachment.zoneResolutionWarning}
                    </p>
                  )}
                </TableCell>
                <TableCell>
                  {isPrimary ? (
                    <Badge variant="secondary">Primary</Badge>
                  ) : (
                    <span className="text-muted-foreground">Resolves only</span>
                  )}
                </TableCell>
                <TableCell className="text-right">
                  {canUpdate && isPrimary && (
                    <RowAction
                      icon={StarOff}
                      label={`Stop using this as the primary zone of ${networkName}`}
                      title="Stop using as primary zone"
                      disabled={mutation.isPending}
                      onClick={async () => {
                        const confirmed = await confirmAction({
                          title: "Stop using as primary zone",
                          description: `VMs on ${networkName} lose their automatic names in ${zone.name}. Records you created stay.`,
                          confirmLabel: "Stop Using",
                        });
                        if (confirmed) {
                          mutation.mutate(() =>
                            networksApi.update(networkId, {
                              clearPrimaryDnsZone: true,
                              // Someone may have picked another zone since
                              // this page loaded; that choice stays.
                              expectedPrimaryDnsZoneId: zone.id,
                            })
                          );
                        }
                      }}
                    />
                  )}
                  {canUpdate && permissions.attach && !isPrimary && (
                    <RowAction
                      icon={Star}
                      label={`Make this the primary zone of ${networkName}`}
                      title="Make primary zone"
                      disabled={mutation.isPending}
                      onClick={async () => {
                        const confirmed = await confirmAction({
                          title: "Make primary zone",
                          description: `VMs on ${networkName} get names in ${zone.name}, in place of any primary zone the network has now.`,
                          confirmLabel: "Make Primary",
                        });
                        if (confirmed) {
                          mutation.mutate(() =>
                            dnsApi.attachNetwork(zone.id, networkId, true)
                          );
                        }
                      }}
                    />
                  )}
                  {permissions.detach && (
                    <RowAction
                      icon={Unlink}
                      destructive
                      label={`Detach ${networkName}`}
                      title={
                        isPrimary
                          ? "Stop using this as the primary zone before detaching"
                          : "Detach network"
                      }
                      disabled={isPrimary || mutation.isPending}
                      onClick={async () => {
                        const confirmed = await confirmAction({
                          title: "Detach network",
                          description: `VMs on ${networkName} will no longer resolve names in ${zone.name}.`,
                          confirmLabel: "Detach",
                        });
                        if (confirmed) {
                          mutation.mutate(() =>
                            dnsApi.detachNetwork(zone.id, networkId)
                          );
                        }
                      }}
                    />
                  )}
                </TableCell>
              </TableRow>
            );
          })}
        </ResourceTable>
      </CardContent>
      {attaching && (
        <AttachNetworkDialog
          zone={zone}
          networks={available}
          onClose={() => setAttaching(false)}
          onSaved={onChanged}
        />
      )}
    </Card>
  );
}
