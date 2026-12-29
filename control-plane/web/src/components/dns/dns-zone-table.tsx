"use client";

import { useState } from "react";
import Link from "next/link";
import { Pencil, Trash2 } from "lucide-react";
import { toast } from "sonner";

import { Badge } from "@/components/ui/badge";
import { LabelBadges, metadataTargets, useLabelSelection } from "@/components/metadata";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { dnsApi, type DNSZone } from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import { usePermissions } from "@/lib/hooks";
import { confirmAction } from "@/providers/confirmation-provider";

interface DNSZoneTableProps {
  zones: DNSZone[];
  /** The whole filtered list, when `zones` is one page of it. */
  allItems?: DNSZone[];
  isLoading: boolean;
  onEdit: (zone: DNSZone) => void;
  onDeleted: () => void;
}

export function DNSZoneTable({
  zones,
  allItems,
  isLoading,
  onEdit,
  onDeleted,
}: DNSZoneTableProps) {
  const [busyId, setBusyId] = useState<string | null>(null);
  const { permissions } = usePermissions(
    zones.flatMap((zone) =>
      (["update", "delete"] as const).map((verb) => ({
        key: `${verb}:${zone.id}`,
        action: `dns:${verb}`,
        node: { type: "dns_zone" as const, id: zone.id },
      }))
    )
  );

  const remove = async (zone: DNSZone) => {
    const confirmed = await confirmAction({
      title: "Delete DNS zone",
      description: `Delete "${zone.name}" and its ${zone.recordCount} record(s)? This can't be undone.`,
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    setBusyId(zone.id);
    try {
      await dnsApi.deleteZone(zone.id);
      toast.success(`DNS zone "${zone.name}" deleted`);
      onDeleted();
    } catch (error) {
      toast.error(errorMessage(error, "Failed to delete DNS zone"));
    } finally {
      setBusyId(null);
    }
  };

  const selection = useLabelSelection(zones, metadataTargets.dnsZone, allItems);

  return (
    <ResourceTable
      selection={selection.table}
      columns={["Name", "Records", "Networks"]}
      isLoading={isLoading}
      isEmpty={zones.length === 0}
      emptyMessage="No DNS zones found. Create one to get started."
    >
      {zones.map((zone) => (
        <TableRow key={zone.id}>
          {selection.cell(zone)}
          <TableCell>
            <Link
              href={`/dns-zones/${zone.id}`}
              className="font-medium text-info hover:underline"
            >
              {zone.name}
            </Link>
            {zone.inboundEnabled && (
              <Badge variant="outline" className="ml-2">
                Outside
              </Badge>
            )}
            {zone.description && (
              <p className="text-xs text-muted-foreground">
                {zone.description}
              </p>
            )}
            <LabelBadges labels={zone.labels} />
          </TableCell>
          <TableCell className="text-foreground/80">
            {zone.recordCount}
          </TableCell>
          <TableCell className="text-foreground/80">
            {zone.networks
              .map((network) => network.networkName)
              .join(", ") || "—"}
          </TableCell>
          <TableCell className="text-right">
            {permissions[`update:${zone.id}`] && (
              <RowAction
                icon={Pencil}
                label={`Edit ${zone.name}`}
                title="Edit DNS zone"
                onClick={() => onEdit(zone)}
              />
            )}
            {permissions[`delete:${zone.id}`] && (
              <RowAction
                icon={Trash2}
                destructive
                label={`Delete ${zone.name}`}
                title={
                  zone.networks.length > 0
                    ? "Detach its networks before deleting"
                    : "Delete DNS zone"
                }
                disabled={zone.networks.length > 0}
                busy={busyId === zone.id}
                onClick={() => void remove(zone)}
              />
            )}
          </TableCell>
        </TableRow>
      ))}
    </ResourceTable>
  );
}
