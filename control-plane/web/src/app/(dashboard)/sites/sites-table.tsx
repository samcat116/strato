"use client";

import type { Dispatch, SetStateAction } from "react";
import { useState } from "react";
import {
  Archive,
  ChevronLeft,
  ChevronRight,
  Database,
  MoreHorizontal,
  Network,
  Router,
  Pencil,
  Plus,
  Search,
  Tags,
  Trash2,
} from "lucide-react";
import { AccessAction } from "@/components/policies";
import { Button } from "@/components/ui/button";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { Input } from "@/components/ui/input";
import type { useLabeledResourceList } from "@/components/ui/resource-list-controls";
import { Skeleton } from "@/components/ui/skeleton";
import { LabelBadges, metadataTargets, MetadataDialog, useLabelSelection } from "@/components/metadata";
import { MetadataFilterBar } from "@/components/metadata/metadata-filter-bar";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import type { Agent, Site, VM } from "@/types/api";
import {
  STATUS_STYLES,
  siteCapacity,
  siteInstances,
  siteMembers,
  displayStatus,
  type StatusFilter,
} from "./site-model";

interface SitesTableProps {
  sites: Site[];
  isLoading: boolean;
  agents: Agent[];
  vms: VM[];
  agentsKnown: boolean;
  vmsKnown: boolean;
  list: ReturnType<typeof useLabeledResourceList<Site>>;
  statusFilter: StatusFilter;
  setStatusFilter: Dispatch<SetStateAction<StatusFilter>>;
  canCreate: boolean;
  canManage: (site: Site) => boolean;
  deletePending: boolean;
  deletingSiteId?: string;
  onCreate: () => void;
  onEdit: (site: Site) => void;
  onCephStorage: (site: Site) => void;
  onObjectStorage: (site: Site) => void;
  onUplink: (site: Site) => void;
  onUplinkAddresses: (site: Site) => void;
  onDelete: (site: Site) => void;
}

export function SitesTable({
  sites,
  isLoading,
  agents,
  vms,
  agentsKnown,
  vmsKnown,
  list: { controls, pageItems, filteredItems },
  statusFilter,
  setStatusFilter,
  canCreate,
  canManage,
  deletePending,
  deletingSiteId,
  onCreate,
  onEdit,
  onCephStorage,
  onObjectStorage,
  onUplink,
  onUplinkAddresses,
  onDelete,
}: SitesTableProps) {
  const selection = useLabelSelection(pageItems, metadataTargets.site, filteredItems);
  const [labeling, setLabeling] = useState<Site | null>(null);

  return (
    <section className="overflow-hidden rounded-[11px] border border-border bg-card">
      <div className="flex flex-col gap-3 border-b border-border px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
        <div className="relative w-full sm:w-52">
          <Search className="absolute left-2.5 top-2.5 h-3.5 w-3.5 text-muted-foreground" />
          <Input
            type="search"
            aria-label="Search sites"
            placeholder="Search sites…"
            value={controls.query}
            onChange={(event) => controls.onQueryChange(event.target.value)}
            className="h-8 pl-8 text-[12px]"
          />
        </div>
        <div className="flex gap-1.5 overflow-x-auto">
          {(["all", "healthy", "degraded", "provisioning"] as StatusFilter[]).map(
            (filter) => (
              <Button
                key={filter}
                type="button"
                size="sm"
                variant={statusFilter === filter ? "default" : "outline"}
                className="h-8 rounded-full px-3 text-[11.5px] capitalize"
                onClick={() => setStatusFilter(filter)}
              >
                {filter}
              </Button>
            )
          )}
        </div>
      </div>
      <div className="border-b border-border px-4 py-3">
        <MetadataFilterBar {...controls.metadataFilter} />
      </div>

      {selection.table?.bar && <div className="px-4 pt-3">{selection.table.bar}</div>}
      {isLoading ? (
        <div className="space-y-2 p-4">
          {Array.from({ length: 4 }).map((_, index) => (
            <Skeleton key={index} className="h-14 w-full" />
          ))}
        </div>
      ) : sites.length === 0 ? (
        <div className="px-4 py-12 text-center">
          <div className="text-[13.5px] font-semibold">No sites yet</div>
          <p className="mx-auto mt-1 max-w-md text-[12.5px] text-muted-foreground">
            A site is an availability zone whose agents share one network.
          </p>
          {canCreate && (
            <Button size="sm" className="mt-4" onClick={onCreate}>
              <Plus className="h-3.5 w-3.5" />
              Create the first site
            </Button>
          )}
        </div>
      ) : pageItems.length === 0 ? (
        <div className="px-4 py-10 text-center text-[12.5px] text-muted-foreground">
          No sites match the current search and filter.
        </div>
      ) : (
        <Table>
          <TableHeader>
            <TableRow className="border-border hover:bg-transparent">
              {selection.table && <TableHead className="w-8 pl-4">{selection.table.header}</TableHead>}
              <TableHead className="w-10 px-4" />
              <TableHead className="text-[10.5px] font-semibold uppercase tracking-[0.4px] text-muted-foreground">Site</TableHead>
              <TableHead className="text-[10.5px] font-semibold uppercase tracking-[0.4px] text-muted-foreground">Region</TableHead>
              <TableHead className="text-[10.5px] font-semibold uppercase tracking-[0.4px] text-muted-foreground">Agents</TableHead>
              <TableHead className="text-[10.5px] font-semibold uppercase tracking-[0.4px] text-muted-foreground">VMs</TableHead>
              <TableHead className="min-w-52 text-[10.5px] font-semibold uppercase tracking-[0.4px] text-muted-foreground">Capacity</TableHead>
              <TableHead className="text-[10.5px] font-semibold uppercase tracking-[0.4px] text-muted-foreground">Controller</TableHead>
              <TableHead className="text-[10.5px] font-semibold uppercase tracking-[0.4px] text-muted-foreground">Lifecycle</TableHead>
              <TableHead className="w-12" />
            </TableRow>
          </TableHeader>
          <TableBody>
            {pageItems.map((site) => {
              const members = siteMembers(site.id, agents);
              const instances = siteInstances(site.id, agents, vms);
              const capacity = siteCapacity(members);
              const status = displayStatus(site, members, agentsKnown);
              const controller = site.networkControllerAgentId
                ? agents.find(
                    (agent) =>
                      agent.id.toLowerCase() ===
                      site.networkControllerAgentId!.toLowerCase()
                  )
                : undefined;
              return (
                <TableRow key={site.id} className="border-border hover:bg-background/60">
                  {selection.cell(site)}
                  <TableCell className="px-4">
                    <span className="block h-2.5 w-2.5 rounded-full" style={{ background: STATUS_STYLES[status].dot }} title={STATUS_STYLES[status].label} />
                  </TableCell>
                  <TableCell>
                    <div className="font-mono text-[13px] font-semibold">{site.name}</div>
                    <div className="max-w-48 truncate font-mono text-[11px] text-muted-foreground">
                      {site.locationLabel || site.description || "No location set"}
                    </div>
                    <LabelBadges labels={site.labels} />
                  </TableCell>
                  <TableCell className="font-mono text-[12.5px] text-muted-foreground">{site.regionCode || "—"}</TableCell>
                  <TableCell className="font-mono text-[12.5px] text-muted-foreground">{agentsKnown ? members.length : "—"}</TableCell>
                  <TableCell className="font-mono text-[12.5px] text-muted-foreground">{vmsKnown && agentsKnown ? instances.length : "—"}</TableCell>
                  <TableCell>
                    {agentsKnown ? (
                      <div className="flex min-w-44 items-center gap-2">
                        <div className="h-1.5 flex-1 overflow-hidden rounded-full bg-muted" role="progressbar" aria-label={`${site.name} reserved vCPU`} aria-valuemin={0} aria-valuemax={100} aria-valuenow={capacity}>
                          <div className="h-full rounded-full bg-foreground" style={{ width: `${capacity}%` }} />
                        </div>
                        <span className="w-9 font-mono text-[11.5px] text-muted-foreground">{members.some((agent) => agent.isOnline) ? `${capacity}%` : "—"}</span>
                      </div>
                    ) : <span className="text-muted-foreground">—</span>}
                  </TableCell>
                  <TableCell>
                    <div className="max-w-44 truncate font-mono text-[11.5px] text-muted-foreground">
                      {site.networkControllerIssue
                        ? "Unavailable"
                        : controller?.name ?? (site.networkControllerAgentId ? `${site.networkControllerAgentId.slice(0, 8)}…` : "Not designated")}
                    </div>
                  </TableCell>
                  <TableCell>
                    <span className="rounded-full bg-muted px-2 py-1 font-mono text-[10.5px] capitalize text-foreground/75">{site.status}</span>
                  </TableCell>
                  <TableCell className="pr-3 text-right">
                    <AccessAction type="site" id={site.id} name={site.name} />
                    {canManage(site) && (
                      <DropdownMenu>
                        <DropdownMenuTrigger asChild>
                          <Button variant="ghost" size="icon-sm" aria-label={`Actions for ${site.name}`} disabled={deletePending && deletingSiteId === site.id}>
                            <MoreHorizontal className="h-4 w-4" />
                          </Button>
                        </DropdownMenuTrigger>
                        <DropdownMenuContent align="end">
                          <DropdownMenuItem onClick={() => onEdit(site)}>
                            <Pencil className="h-4 w-4" />Edit site
                          </DropdownMenuItem>
                          <DropdownMenuItem onClick={() => setLabeling(site)}>
                            <Tags className="h-4 w-4" />Labels and annotations
                          </DropdownMenuItem>
                          <DropdownMenuItem onClick={() => onCephStorage(site)}>
                            <Database className="h-4 w-4" />Ceph storage
                          </DropdownMenuItem>
                          <DropdownMenuItem onClick={() => onObjectStorage(site)}>
                            <Archive className="h-4 w-4" />S3 gateway
                          </DropdownMenuItem>
                          <DropdownMenuItem onClick={() => onUplink(site)}>
                            <Router className="h-4 w-4" />Uplink
                          </DropdownMenuItem>
                          <DropdownMenuItem onClick={() => onUplinkAddresses(site)}>
                            <Network className="h-4 w-4" />Uplink addresses
                          </DropdownMenuItem>
                          <DropdownMenuSeparator />
                          <DropdownMenuItem variant="destructive" onClick={() => onDelete(site)}>
                            <Trash2 className="h-4 w-4" />Delete site
                          </DropdownMenuItem>
                        </DropdownMenuContent>
                      </DropdownMenu>
                    )}
                  </TableCell>
                </TableRow>
              );
            })}
          </TableBody>
        </Table>
      )}
    
      {controls.totalPages > 1 && (
        <div className="flex items-center justify-between border-t border-border px-4 py-3 font-mono text-[11.5px] text-muted-foreground">
          <span>Page {controls.page} of {controls.totalPages} · {controls.filteredCount} results</span>
          <div className="flex gap-1">
            <Button variant="outline" size="icon-sm" aria-label="Previous page" disabled={controls.page <= 1} onClick={() => controls.onPageChange(controls.page - 1)}><ChevronLeft className="h-4 w-4" /></Button>
            <Button variant="outline" size="icon-sm" aria-label="Next page" disabled={controls.page >= controls.totalPages} onClick={() => controls.onPageChange(controls.page + 1)}><ChevronRight className="h-4 w-4" /></Button>
          </div>
        </div>
      )}
      {labeling && (
        <MetadataDialog target={metadataTargets.site(labeling)} onClose={() => setLabeling(null)} />
      )}
    </section>
  );
}
