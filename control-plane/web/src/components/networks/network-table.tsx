"use client";

import { AccessAction } from "@/components/policies";
import { RowAction } from "@/components/ui/row-action";
import {
  LabelBadges,
  MetadataRowAction,
  metadataTargets,
  useLabelSelection,
} from "@/components/metadata";
import { ResourceTable } from "@/components/ui/resource-table";
import { errorMessage } from "@/lib/errors";

import { confirmAction } from "@/providers/confirmation-provider";

import { useState } from "react";
import { Pencil, RadioTower, Shield, Trash2 } from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { TableCell, TableRow } from "@/components/ui/table";
import { networksApi } from "@/lib/api/networks";
import { toast } from "sonner";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { networkSubnets } from "@/lib/network-label";
import type { ActionCheckItem, Network } from "@/types/api";

interface NetworkTableProps {
  networks: Network[];
  /** The whole filtered list, when `networks` is one page of it. */
  allItems?: Network[];
  isLoading?: boolean;
  onRefresh?: () => void;
  onEdit?: (network: Network) => void;
  onManageACL?: (network: Network, canManage: boolean) => void;
}

export function NetworkTable({
  networks,
  allItems,
  isLoading,
  onRefresh,
  onEdit,
  onManageACL,
}: NetworkTableProps) {
  const [busyId, setBusyId] = useState<string | null>(null);
  const { permissions } = usePermissions(
    networks.flatMap((network): ActionCheckItem[] =>
      network.id
        ? [
            { key: `read:${network.id}`, action: "network:read", node: { type: "network", id: network.id } },
            { key: `update:${network.id}`, action: "network:update", node: { type: "network", id: network.id } },
            { key: `announce:${network.id}`, action: "network:announce", node: { type: "network", id: network.id } },
            { key: `announceAt:${network.id}`, action: "network:announce", node: { type: "site", id: network.siteId } },
            { key: `delete:${network.id}`, action: "network:delete", node: { type: "network", id: network.id } },
          ]
        : []
    )
  );

  const handleDelete = async (network: Network) => {
    if (!network.id) return;
    if (!await confirmAction(`Delete network "${network.name}"? This can't be undone.`)) {
      return;
    }
    setBusyId(network.id);
    try {
      await networksApi.delete(network.id);
      toast.success(`Deleted network "${network.name}"`);
      onRefresh?.();
    } catch (error) {
      toast.error(
        errorMessage(error, "Failed to delete network")
      );
    } finally {
      setBusyId(null);
    }
  };

  const handleAnnounce = async (network: Network) => {
    if (!network.id) return;
    const announced = !!network.announcement;
    const subnets = networkSubnets(network).join(" and ");
    const confirmed = await confirmAction(
      announced
        ? {
            title: `Stop announcing "${network.name}"`,
            description: `Outside clients will no longer reach ${subnets} without a static route. Connections to floating IPs on this network are interrupted briefly.`,
            confirmLabel: "Stop Announcing",
          }
        : {
            title: `Announce "${network.name}"`,
            description: `The site announces ${subnets} to its BGP routers, so outside clients reach these VMs at their private addresses. Security groups still apply. Floating IPs on this network then go through the project's gateway host, and their connections are interrupted briefly.`,
            confirmLabel: "Announce",
          }
    );
    if (!confirmed) return;
    setBusyId(network.id);
    try {
      await networksApi.setAnnounced(network.id, !announced);
      toast.success(
        announced
          ? `"${network.name}" is no longer announced`
          : `"${network.name}" is announced outside`
      );
      onRefresh?.();
    } catch (error) {
      toast.error(errorMessage(error, "Failed to change the announcement"));
    } finally {
      setBusyId(null);
    }
  };

  const selection = useLabelSelection(networks, metadataTargets.network, allItems);

  return (
    <ResourceTable
      selection={selection.table}
      columns={[
        "Name",
        "Subnet",
        "Gateway",
        "DHCP / DNS",
        "Scope",
        "Interfaces",
      ]}
      isLoading={isLoading}
      isEmpty={networks.length === 0}
      emptyMessage="No networks found. Create one to get started."
    >
      {networks.map((network) => {
        const inUse = network.attachedInterfaceCount > 0;
        const deletable = !inUse;
        const canManageACL = Boolean(permissions[`update:${network.id}`]);
        return (
          <TableRow key={network.id}>
            {selection.cell(network)}
            <TableCell>
              <span className="font-medium text-foreground">
                {network.name}
              </span>
              {!network.externalAccess && (
                <Badge
                  variant="outline"
                  className="ml-2 border-input text-muted-foreground"
                  title="Guests on this network can't reach anything outside the project"
                >
                  Internal only
                </Badge>
              )}
              {network.announcement && (
                <Badge
                  variant="outline"
                  className="ml-2 border-input text-muted-foreground"
                  title="Outside clients reach this network's VMs at their private addresses"
                >
                  Announced
                </Badge>
              )}
              <LabelBadges labels={network.labels} />
            </TableCell>
            <TableCell className="text-foreground/80 font-mono text-sm">
              {networkSubnets(network).map((subnet) => (
                <div key={subnet}>{subnet}</div>
              ))}
            </TableCell>
            <TableCell className="text-foreground/80 font-mono text-sm">
              {network.gateway6 && <div>{network.gateway6}</div>}
              {(network.gateway || !network.gateway6) && <div>{network.gateway ?? "—"}</div>}
            </TableCell>
            <TableCell className="text-foreground/80 text-sm">
              {/* The badge reports addressing; the DNS line is outside it
                  because static networks carry resolvers too — cloud-init
                  delivers them at VM creation. */}
              <div className="space-y-0.5">
                {network.dhcpEnabled ? (
                  <Badge className="bg-info/15 text-info border-info/40">
                    DHCP
                  </Badge>
                ) : (
                  <Badge
                    variant="outline"
                    className="border-input text-muted-foreground"
                  >
                    Static
                  </Badge>
                )}
                <div className="text-xs text-muted-foreground font-mono">
                  {/* With the resolver on, these are its upstream forwarders
                      rather than what guests are told, so the label has to
                      say which reading applies (STR-40). */}
                  {network.resolverEnabled
                    ? network.dnsServers.length > 0
                      ? `resolver → ${network.dnsServers.join(", ")}`
                      : "resolver, no forwarders"
                    : network.dnsServers.length > 0
                      ? network.dnsServers.join(", ")
                      : "no DNS"}
                </div>
                {network.resolverEnabled && !!network.resolverAddresses?.length && (
                  <div className="text-xs text-muted-foreground font-mono">
                    at {network.resolverAddresses.join(", ")}
                  </div>
                )}
                {/* A network with a DNS zone attached whose guests are not
                    pointed at anything serving it (STR-201). Rendered in full
                    rather than truncated: the string names the remedy, and
                    the state is otherwise invisible — the zone realizes, the
                    resolver would answer, and the guest simply never asks. */}
                {network.zoneResolutionWarning && (
                  <div className="text-xs text-warning max-w-xs text-pretty">
                    {network.zoneResolutionWarning}
                  </div>
                )}
                {network.privateObjectStorage &&
                  (network.privateObjectStorageWarning ? (
                    <div className="text-xs text-warning max-w-xs text-pretty">
                      {network.privateObjectStorageWarning}
                    </div>
                  ) : (
                    <div className="text-xs text-muted-foreground">
                      private object storage
                    </div>
                  ))}
                {network.uplinkAddress && (
                  <div className="text-xs text-muted-foreground font-mono">
                    uplink{" "}
                    {[network.uplinkAddress, network.uplinkAddress6].filter(Boolean).join(", ")}
                  </div>
                )}
                {!network.subnet && network.externalAccess && network.nat64 && (
                  <div className="text-xs text-muted-foreground max-w-xs text-pretty">
                    {network.nat64 === "off"
                      ? "NAT64 is off. Guests can't reach IPv4-only destinations."
                      : network.resolverEnabled
                        ? "NAT64 for IPv4-only names"
                        : "Resolver off. Strato supplies no NAT64 addresses."}
                  </div>
                )}
                {network.uplinkWarning && (
                  <div className="text-xs text-warning" title={network.uplinkWarning}>
                    {network.subnet ? "Shares its uplink address" : "Limited external access"}
                  </div>
                )}
              </div>
            </TableCell>
            <TableCell className="text-foreground/80">
              {network.projectId ? "Project" : "Global"}
            </TableCell>
            <TableCell className="text-foreground/80">
              {network.attachedInterfaceCount}
            </TableCell>
            <TableCell className="text-right">
              <MetadataRowAction target={metadataTargets.network(network)} />
              <AccessAction type="network" id={network.id} name={network.name} />
              {permissions[`read:${network.id}`] && (
                <RowAction
                  icon={Shield}
                  label={`${canManageACL ? "Manage" : "View"} ACL for ${network.name}`}
                  title={canManageACL ? "Manage stateless network ACL" : "View stateless network ACL"}
                  onClick={() => onManageACL?.(network, canManageACL)}
                  disabled={busyId === network.id}
                />
              )}
              {/* Without an uplink address of its own the server would refuse. */}
              {permissions[`announce:${network.id}`] &&
                permissions[`announceAt:${network.id}`] &&
                (network.announcement || network.uplinkAddress) && (
                  <RowAction
                    icon={RadioTower}
                    label={`${network.announcement ? "Stop announcing" : "Announce"} ${network.name}`}
                    title={
                      network.announcement
                        ? "Stop announcing the private subnets outside"
                        : "Announce the private subnets outside"
                    }
                    onClick={() => void handleAnnounce(network)}
                    disabled={busyId === network.id}
                  />
                )}
              {permissions[`update:${network.id}`] && (
                <RowAction
                  icon={Pencil}
                  label={`Edit ${network.name}`}
                  title="Edit gateway, external access and DHCP settings"
                  onClick={() => onEdit?.(network)}
                  disabled={busyId === network.id}
                />
              )}
              {permissions[`delete:${network.id}`] && (
                <RowAction
                  icon={Trash2}
                  label={`Delete ${network.name}`}
                  title={
                    inUse ? "Detach all interfaces before deleting" : "Delete"
                  }
                  onClick={() => handleDelete(network)}
                  destructive
                  disabled={!deletable}
                  busy={busyId === network.id}
                />
              )}
            </TableCell>
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
