"use client";

import { useState } from "react";
import { Pencil, Plus, Trash2 } from "lucide-react";
import { toast } from "sonner";

import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { PlaceAccess } from "@/components/policies";
import {
  Card,
  CardAction,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import {
  DetailPageHeader,
  DetailPageLoading,
  DetailPageShell,
} from "@/components/ui/detail-page-shell";
import { DetailQueryError } from "@/components/ui/detail-query-error";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  LabelBadges,
  MetadataCard,
  MetadataRowAction,
  metadataTargets,
  useLabelSelection,
} from "@/components/metadata";
import {
  ResourceListControls,
  useLabeledResourceList,
} from "@/components/ui/resource-list-controls";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import {
  dnsApi,
  type DNSRecord,
  type DNSZone,
} from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import { usePermissions } from "@/lib/hooks";
import {
  useDNSRecords,
  useDNSRecordSet,
  useDNSZone,
  useInvalidateDNS,
} from "@/lib/hooks/use-networking-services";
import { confirmAction } from "@/providers/confirmation-provider";
import { DNSRecordFormDialog } from "./dns-record-form-dialog";
import { DNSZoneFormDialog } from "./dns-zone-form-dialog";
import { DNSZoneNetworksCard } from "./dns-zone-networks-card";
import { DNSZoneOutsideCard } from "./dns-zone-outside-card";

const BACK = { backHref: "/dns-zones", backLabel: "Back to DNS Zones" };

const searchText = (record: DNSRecord) =>
  `${record.fqdn} ${record.type} ${record.value}`;

function RecordsCard({
  zone,
  onChanged,
}: {
  zone: DNSZone;
  onChanged: () => void;
}) {
  const query = useDNSRecords(zone.id);
  const { data: records = [], isLoading } = query;
  const list = useLabeledResourceList(records, searchText);
  const selection = useLabelSelection(
    list.pageItems,
    metadataTargets.dnsRecord(zone),
    list.filteredItems
  );
  const [form, setForm] = useState<"create" | DNSRecord | null>(null);
  const [busyId, setBusyId] = useState<string | null>(null);
  const { permissions } = usePermissions([
    {
      key: "create",
      action: "dns:create",
      node: { type: "dns_zone", id: zone.id },
    },
    ...list.pageItems.flatMap((record) =>
      (["update", "delete"] as const).map((verb) => ({
        key: `${verb}:${record.id}`,
        action: `dns:${verb}`,
        node: { type: "dns_record" as const, id: record.id },
      }))
    ),
  ]);

  const remove = async (record: DNSRecord) => {
    const confirmed = await confirmAction({
      title: "Delete DNS record",
      description: `Delete the ${record.type} record for ${record.fqdn} (${record.value})?`,
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    setBusyId(record.id);
    try {
      await dnsApi.deleteRecord(zone.id, record.id);
      toast.success("DNS record deleted");
      onChanged();
    } catch (error) {
      toast.error(errorMessage(error, "Failed to delete DNS record"));
    } finally {
      setBusyId(null);
    }
  };

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-lg font-semibold">
          Records ({records.length})
        </CardTitle>
        <CardDescription>Records you manage in this zone.</CardDescription>
        {permissions.create && (
          <CardAction>
            <Button onClick={() => setForm("create")}>
              <Plus />
              Create Record
            </Button>
          </CardAction>
        )}
      </CardHeader>
      <CardContent>
        <QueryErrorNotice
          resource="DNS records"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        <ResourceListControls label="records" {...list.controls} />
        <ResourceTable
          selection={selection.table}
          columns={["Name", "Type", "Value", "TTL"]}
          isLoading={isLoading}
          isEmpty={list.pageItems.length === 0}
          emptyMessage="No records found."
        >
          {list.pageItems.map((record) => (
            <TableRow key={record.id}>
              {selection.cell(record)}
              <TableCell className="font-mono font-medium">
                {record.name}
                <LabelBadges labels={record.labels} />
              </TableCell>
              <TableCell>
                <Badge variant="outline">{record.type}</Badge>
              </TableCell>
              <TableCell className="max-w-md font-mono break-all whitespace-normal text-foreground/80">
                {record.value}
              </TableCell>
              <TableCell className="text-foreground/80">{record.ttl}</TableCell>
              <TableCell className="text-right">
                <MetadataRowAction target={metadataTargets.dnsRecord(zone)(record)} />
                {permissions[`update:${record.id}`] && (
                  <RowAction
                    icon={Pencil}
                    label={`Edit ${record.fqdn} ${record.type}`}
                    title="Edit record"
                    onClick={() => setForm(record)}
                  />
                )}
                {permissions[`delete:${record.id}`] && (
                  <RowAction
                    icon={Trash2}
                    destructive
                    label={`Delete ${record.fqdn} ${record.type}`}
                    title="Delete record"
                    busy={busyId === record.id}
                    onClick={() => void remove(record)}
                  />
                )}
              </TableCell>
            </TableRow>
          ))}
        </ResourceTable>
      </CardContent>
      {form && (
        <DNSRecordFormDialog
          zone={zone}
          record={form === "create" ? undefined : form}
          onClose={() => setForm(null)}
          onSaved={onChanged}
        />
      )}
    </Card>
  );
}

/** The VM-derived part of the zone, which is assembled and never stored. */
function DerivedRecordsCard({ zone }: { zone: DNSZone }) {
  const query = useDNSRecordSet(zone.id);
  const derived = (query.data?.records ?? []).filter(
    (record) => record.origin === "derived"
  );

  return (
    <Card>
      <CardHeader>
        <CardTitle
          className="text-lg font-semibold"
          info="One for each VM on a network that uses this as its primary zone."
        >
          VM Records ({derived.length})
        </CardTitle>
      </CardHeader>
      <CardContent>
        <QueryErrorNotice
          resource="VM records"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        <ResourceTable
          columns={["Name", "Type", "Values", "TTL"]}
          hasActions={false}
          isLoading={query.isLoading}
          isEmpty={derived.length === 0}
          emptyMessage="No VM records."
        >
          {derived.map((record) => (
            <TableRow key={`${record.name}:${record.type}`}>
              <TableCell className="font-mono font-medium">
                {record.name}
              </TableCell>
              <TableCell>
                <Badge variant="outline">{record.type}</Badge>
              </TableCell>
              <TableCell className="max-w-md font-mono break-all whitespace-normal text-foreground/80">
                {record.values.join(", ")}
              </TableCell>
              <TableCell className="text-foreground/80">{record.ttl}</TableCell>
            </TableRow>
          ))}
        </ResourceTable>
      </CardContent>
    </Card>
  );
}

export function DNSZoneDetailPage({ id }: { id: string }) {
  const query = useDNSZone(id);
  const zone = query.data;
  const invalidate = useInvalidateDNS();
  const refresh = () => void invalidate();
  const [editing, setEditing] = useState(false);
  const { permissions } = usePermissions([
    { key: "update", action: "dns:update", node: { type: "dns_zone", id } },
  ]);

  if (query.isLoading) return <DetailPageLoading />;
  if (!zone) {
    return (
      <DetailQueryError
        resourceName="DNS zone"
        {...BACK}
        error={query.error}
        onRetry={() => void query.refetch()}
      />
    );
  }

  return (
    <DetailPageShell>
      <DetailPageHeader
        {...BACK}
        title={zone.name}
        description={zone.description || undefined}
        actions={
          permissions.update && (
            <Button variant="outline" onClick={() => setEditing(true)}>
              <Pencil />
              Edit
            </Button>
          )
        }
      />
      <RecordsCard zone={zone} onChanged={refresh} />
      <MetadataCard target={metadataTargets.dnsZone(zone)} />
      <DNSZoneOutsideCard zone={zone} onChanged={refresh} />
      <DNSZoneNetworksCard zone={zone} onChanged={refresh} />
      <DerivedRecordsCard zone={zone} />
      <PlaceAccess type="dns_zone" id={zone.id} />
      {editing && (
        <DNSZoneFormDialog
          zone={zone}
          projectId={zone.projectId}
          onClose={() => setEditing(false)}
          onSaved={refresh}
        />
      )}
    </DetailPageShell>
  );
}
