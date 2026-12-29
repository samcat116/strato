"use client";

import { useMetadataDraft } from "@/components/metadata";
import { errorMessage } from "@/lib/errors";

import { confirmAction } from "@/providers/confirmation-provider";

import { useMemo, useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { Plus } from "lucide-react";
import { toast } from "sonner";
import { KpiCard, reservedPercent } from "@/components/overview";
import { GatewayDialog } from "@/components/object-storage";
import { CephStorageDialog } from "@/components/sites/ceph-storage-dialog";
import { UplinkDialog } from "@/components/sites/uplink-dialog";
import { UplinkAddressesDialog } from "@/components/sites/uplink-addresses-dialog";
import { Button } from "@/components/ui/button";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { useLabeledResourceList } from "@/components/ui/resource-list-controls";
import { Skeleton } from "@/components/ui/skeleton";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { sitesApi } from "@/lib/api/sites";
import {
  isAgentsForbidden,
  useAgents,
  usePermissions,
  useSites,
  useVMs,
} from "@/lib/hooks";
import { useOrganization } from "@/providers";
import type { Site, UpdateSiteRequest } from "@/types/api";
import { SiteFootprint } from "./site-footprint";
import { SiteFormDialog } from "./site-form-dialog";
import { SitesTable } from "./sites-table";
import {
  EMPTY_FORM,
  displayStatus,
  siteMembers,
  type SiteFormState,
  type StatusFilter,
} from "./site-model";

export default function SitesPage() {
  const queryClient = useQueryClient();
  const { currentOrg } = useOrganization();
  const sitesQuery = useSites();
  const agentsQuery = useAgents();
  const vmsQuery = useVMs();
  const sites = useMemo(() => sitesQuery.data ?? [], [sitesQuery.data]);
  const agents = useMemo(() => agentsQuery.data ?? [], [agentsQuery.data]);
  const vms = useMemo(() => vmsQuery.data ?? [], [vmsQuery.data]);
  const agentsKnown = agentsQuery.data !== undefined;
  const vmsKnown = vmsQuery.data !== undefined;
  const agentsForbidden = isAgentsForbidden(agentsQuery.error);
  const { permissions } = usePermissions([
    ...(currentOrg
      ? [
          {
            key: "create",
            action: "agent:createSite",
            node: { type: "organization" as const, id: currentOrg.id },
          },
        ]
      : []),
    ...sites.map((site) => ({
      key: `manage:${site.id}`,
      action: "site:manage",
      node: { type: "site" as const, id: site.id },
    })),
  ]);

  const [statusFilter, setStatusFilter] = useState<StatusFilter>("all");
  const filteredByStatus = useMemo(
    () =>
      statusFilter === "all"
        ? sites
        : sites.filter(
            (site) =>
              displayStatus(site, siteMembers(site.id, agents), agentsKnown) ===
              statusFilter
          ),
    [agents, agentsKnown, sites, statusFilter]
  );
  const list = useLabeledResourceList(
    filteredByStatus,
    (site) =>
      `${site.name} ${site.description ?? ""} ${site.regionCode ?? ""} ${
        site.locationLabel ?? ""
      } ${site.status}`
  );

  const [dialogOpen, setDialogOpen] = useState(false);
  const [editingSite, setEditingSite] = useState<Site | null>(null);
  const [cephSite, setCephSite] = useState<Site | null>(null);
  const [gatewaySite, setGatewaySite] = useState<Site | null>(null);
  const [uplinkSite, setUplinkSite] = useState<Site | null>(null);
  const [uplinkAddressesSite, setUplinkAddressesSite] = useState<Site | null>(null);
  const [form, setForm] = useState<SiteFormState>(EMPTY_FORM);
  const metadata = useMetadataDraft();

  const invalidate = () => queryClient.invalidateQueries({ queryKey: ["sites"] });

  const closeDialog = () => {
    setDialogOpen(false);
    setEditingSite(null);
    setForm(EMPTY_FORM);
  };

  const openCreate = () => {
    setEditingSite(null);
    setForm(EMPTY_FORM);
    metadata.reset();
    setDialogOpen(true);
  };

  const openEdit = (site: Site) => {
    setEditingSite(site);
    metadata.reset(site);
    setForm({
      burstablePolicy: site.resourceClasses?.find((policy) => policy.kind === "burstable") ?? EMPTY_FORM.burstablePolicy,
      name: site.name,
      description: site.description ?? "",
      status: site.status,
      regionCode: site.regionCode ?? "",
      locationLabel: site.locationLabel ?? "",
      latitude: site.latitude?.toString() ?? "",
      longitude: site.longitude?.toString() ?? "",
      networkControllerAgentId: site.networkControllerAgentId ?? "",
    });
    setDialogOpen(true);
  };

  const createSite = useMutation({
    mutationFn: sitesApi.create,
    onSuccess: () => {
      void invalidate();
      closeDialog();
      toast.success("Site created");
    },
    onError: (error) =>
      toast.error(errorMessage(error, "Failed to create site")),
  });

  const updateSite = useMutation({
    mutationFn: ({ id, data }: { id: string; data: UpdateSiteRequest }) =>
      sitesApi.update(id, data),
    onSuccess: () => {
      void invalidate();
      closeDialog();
      toast.success("Site updated");
    },
    onError: (error) =>
      toast.error(errorMessage(error, "Failed to update site")),
  });

  const deleteSite = useMutation({
    mutationFn: sitesApi.delete,
    onSuccess: () => {
      void invalidate();
      toast.success("Site deleted");
    },
    onError: (error) =>
      toast.error(errorMessage(error, "Failed to delete site")),
  });

  const handleDelete = async (site: Site) => {
    if (
      await confirmAction(
        `Delete site "${site.name}"? This can't be undone. A site with agents can't be deleted.`
      )
    ) {
      deleteSite.mutate(site.id);
    }
  };

  const handleSubmit = (event: FormEvent) => {
    event.preventDefault();
    if (!form.name.trim()) {
      toast.error("Please enter a site name");
      return;
    }
    if (!editingSite && !currentOrg) {
      toast.error("Select an organization before creating a site");
      return;
    }

    const latitude = form.latitude.trim() ? Number(form.latitude) : undefined;
    const longitude = form.longitude.trim() ? Number(form.longitude) : undefined;
    if ((latitude === undefined) !== (longitude === undefined)) {
      toast.error("Provide both latitude and longitude, or neither");
      return;
    }
    if (
      (latitude !== undefined &&
        (Number.isNaN(latitude) || latitude < -90 || latitude > 90)) ||
      (longitude !== undefined &&
        (Number.isNaN(longitude) || longitude < -180 || longitude > 180))
    ) {
      toast.error("Latitude must be -90 to 90 and longitude must be -180 to 180");
      return;
    }

    const changes = metadata.checkedChanges();
    if (!changes) return;
    const details = {
      description: form.description.trim() || undefined,
      status: form.status,
      regionCode: form.regionCode.trim() || undefined,
      locationLabel: form.locationLabel.trim() || undefined,
      latitude,
      longitude,
      ...changes,
    };

    if (editingSite) {
      updateSite.mutate({
        id: editingSite.id,
        data: {
          ...details,
          // A control plane that doesn't know annotations yet clears the labels
          // it isn't sent.
          labels:
            changes.labels ??
            (editingSite.annotations ? undefined : editingSite.labels),
          burstableResourcePolicy: form.burstablePolicy,
          networkControllerAgentId:
            form.networkControllerAgentId || editingSite.networkControllerAgentId,
        },
      });
    } else {
      createSite.mutate({
        name: form.name.trim(),
        organizationId: currentOrg!.id,
        ...details,
      });
    }
  };

  const stats = useMemo(() => {
    const onlineAgents = agents.filter((agent) => agent.isOnline);
    const totalCPU = onlineAgents.reduce(
      (sum, agent) => sum + agent.resources.totalCPU,
      0
    );
    const availableCPU = onlineAgents.reduce(
      (sum, agent) => sum + agent.resources.availableCPU,
      0
    );
    const provisioning = sites.filter(
      (site) =>
        displayStatus(site, siteMembers(site.id, agents), agentsKnown) ===
        "provisioning"
    ).length;
    const usableControllers = sites.filter(
      (site) =>
        !!site.networkControllerAgentId &&
        !site.networkControllerIssue &&
        (!site.networkControllerStatus || site.networkControllerStatus === "online")
    ).length;
    return {
      onlineAgents,
      provisioning,
      live: sites.filter((site) => site.status === "active").length,
      fleetCapacity: reservedPercent(totalCPU, availableCPU),
      runningVMs: vms.filter((vm) => vm.status === "Running").length,
      controllerCoverage:
        sites.length === 0 ? 0 : Math.round((usableControllers / sites.length) * 100),
      usableControllers,
    };
  }, [agents, agentsKnown, sites, vms]);

  const loading = sitesQuery.isLoading || (agentsQuery.isLoading && !agentsForbidden);
  const mutationPending = createSite.isPending || updateSite.isPending;
  const editableAgents = editingSite
    ? agents.filter(
        (agent) =>
          agent.siteId === editingSite.id && agent.networkCapability === "overlay"
      )
    : [];
  const currentControllerMissing =
    editingSite?.networkControllerAgentId &&
    !editableAgents.some((agent) => agent.id === editingSite.networkControllerAgentId);

  return (
    <PageShell>
      <PageHeader
        title="Sites"
        description={
          agentsKnown
            ? `Availability zones · ${stats.live} live · ${stats.provisioning} provisioning`
            : "Availability zones"
        }
        actions={
          permissions.create && (
            <Button onClick={openCreate}>
              <Plus />
              Create Site
            </Button>
          )
        }
      />

      <QueryErrorNotice
        resource="sites"
        error={
          sitesQuery.error ??
          vmsQuery.error ??
          (agentsForbidden ? null : agentsQuery.error)
        }
        hasData={sitesQuery.data !== undefined}
        onRetry={() => {
          void sitesQuery.refetch();
          void vmsQuery.refetch();
          if (!agentsForbidden) void agentsQuery.refetch();
        }}
      />

      {sitesQuery.isLoading ? (
        <Skeleton className="h-[425px] rounded-[11px]" />
      ) : (
        <SiteFootprint
          sites={sites}
          agents={agents}
          agentsKnown={agentsKnown}
          canManage={(site) => !!permissions[`manage:${site.id}`]}
          onEdit={openEdit}
        />
      )}

      {loading ? (
        <div className="grid gap-3 sm:grid-cols-2 xl:grid-cols-5">
          {Array.from({ length: 5 }).map((_, index) => (
            <Skeleton key={index} className="h-[104px] rounded-[11px]" />
          ))}
        </div>
      ) : (
        <div className="grid gap-3 sm:grid-cols-2 xl:grid-cols-5">
          <KpiCard
            label="Sites"
            value={String(sites.length)}
            sub={
              agentsKnown
                ? `${stats.live} live · ${stats.provisioning} provisioning`
                : "fleet status unavailable"
            }
          />
          <KpiCard
            label="Fleet capacity"
            value={agentsKnown ? String(stats.fleetCapacity) : "—"}
            unit={agentsKnown ? "%" : undefined}
            sub={agentsKnown ? "vCPU reserved" : "agent data unavailable"}
          />
          <KpiCard
            label="Agents online"
            value={agentsKnown ? String(stats.onlineAgents.length) : "—"}
            unit={agentsKnown ? `/${agents.length}` : undefined}
            sub={
              agentsKnown && agents.length > 0 && stats.onlineAgents.length === agents.length
                ? "all reporting"
                : agentsKnown
                  ? `${agents.length - stats.onlineAgents.length} unavailable`
                  : "requires fleet access"
            }
            tone={
              agentsKnown && agents.length > stats.onlineAgents.length
                ? "negative"
                : agentsKnown && agents.length > 0
                  ? "positive"
                  : "neutral"
            }
          />
          <KpiCard
            label="VMs"
            value={vmsKnown ? String(vms.length) : "—"}
            sub={vmsKnown ? `${stats.runningVMs} running` : "VM data unavailable"}
          />
          <KpiCard
            label="Controller coverage"
            value={String(stats.controllerCoverage)}
            unit="%"
            sub={`${stats.usableControllers} of ${sites.length} usable`}
            tone={
              sites.length > 0 && stats.usableControllers < sites.length
                ? "warning"
                : sites.length > 0
                  ? "positive"
                  : "neutral"
            }
          />
        </div>
      )}

      <SitesTable
        sites={sites}
        isLoading={sitesQuery.isLoading}
        agents={agents}
        vms={vms}
        agentsKnown={agentsKnown}
        vmsKnown={vmsKnown}
        list={list}
        statusFilter={statusFilter}
        setStatusFilter={setStatusFilter}
        canCreate={!!permissions.create}
        canManage={(site) => !!permissions[`manage:${site.id}`]}
        deletePending={deleteSite.isPending}
        deletingSiteId={deleteSite.variables}
        onCreate={openCreate}
        onEdit={openEdit}
        onCephStorage={setCephSite}
        onObjectStorage={setGatewaySite}
        onUplink={setUplinkSite}
        onUplinkAddresses={setUplinkAddressesSite}
        onDelete={handleDelete}
      />

      {gatewaySite && (
        <GatewayDialog
          key={gatewaySite.id}
          site={gatewaySite}
          onClose={() => setGatewaySite(null)}
        />
      )}
      {uplinkSite && (
        <UplinkDialog
          key={uplinkSite.id}
          site={uplinkSite}
          onClose={() => setUplinkSite(null)}
        />
      )}
      {uplinkAddressesSite && (
        <UplinkAddressesDialog
          key={uplinkAddressesSite.id}
          site={uplinkAddressesSite}
          onClose={() => setUplinkAddressesSite(null)}
        />
      )}

      <CephStorageDialog
        site={cephSite}
        open={cephSite !== null}
        onOpenChange={(open) => {
          if (!open) setCephSite(null);
        }}
      />

      <SiteFormDialog
        open={dialogOpen}
        onOpen={() => setDialogOpen(true)}
        onClose={closeDialog}
        editingSite={editingSite}
        organizationId={currentOrg?.id}
        organizationName={currentOrg?.name}
        metadata={metadata}
        form={form}
        setForm={setForm}
        mutationPending={mutationPending}
        editableAgents={editableAgents}
        currentControllerMissing={!!currentControllerMissing}
        onSubmit={handleSubmit}
      />
    </PageShell>
  );
}
