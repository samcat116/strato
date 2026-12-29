"use client";

import { useCallback, useMemo, useState } from "react";
import { Plus } from "lucide-react";

import {
  AllocateFloatingIPDialog,
  AttachFloatingIPDialog,
  attachableLoadBalancers,
  FloatingIPPoolDialog,
  FloatingIPPoolTable,
  FloatingIPTable,
} from "@/components/floating-ips";
import { Button } from "@/components/ui/button";
import {
  Card,
  CardAction,
  CardContent,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { ProjectRequiredState } from "@/components/ui/project-required-state";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  ResourceListControls,
  useLabeledResourceList,
} from "@/components/ui/resource-list-controls";
import type { FloatingIP, FloatingIPPool } from "@/lib/api/platform-services";
import {
  useNetworks,
  usePermissions,
  useSites,
  useVisibleSites,
  useVMs,
} from "@/lib/hooks";
import {
  useFloatingIPPools,
  useFloatingIPs,
  useInvalidateFloatingIPs,
  useLoadBalancers,
} from "@/lib/hooks/use-networking-services";
import { useOrganization, useProjectContext } from "@/providers";
import type { ActionCheckItem } from "@/types/api";

type OpenDialog =
  | { kind: "allocate" }
  | { kind: "attach"; address: FloatingIP }
  | { kind: "pool"; pool?: FloatingIPPool };

export default function FloatingIPsPage() {
  const { currentProject, isLoading: projectsLoading } = useProjectContext();
  const { currentOrg } = useOrganization();
  const projectId = currentProject?.id;
  const floatingIPsQuery = useFloatingIPs(projectId);
  const { data: floatingIPs = [] } = floatingIPsQuery;
  const poolsQuery = useFloatingIPPools();
  const { data: pools = [] } = poolsQuery;
  // Pools from every organization are listed here, so naming and moving them
  // takes more sites than creating one in the current organization does.
  const sitesQuery = useSites();
  const visibleSitesQuery = useVisibleSites();
  const { data: visibleSites = [] } = visibleSitesQuery;
  const vmsQuery = useVMs();
  const vms = vmsQuery.data;
  const projectVMs = useMemo(
    () => (vms ?? []).filter((vm) => vm.projectId === projectId),
    [vms, projectId]
  );
  const loadBalancersQuery = useLoadBalancers(projectId);
  const { data: loadBalancers = [] } = loadBalancersQuery;
  const { data: networks = [] } = useNetworks(projectId);
  const invalidate = useInvalidateFloatingIPs();
  const [dialog, setDialog] = useState<OpenDialog | null>(null);

  const checks: ActionCheckItem[] = [];
  if (projectId) {
    checks.push({
      key: "allocate",
      action: "floatingip:create",
      node: { type: "project", id: projectId },
    });
  }
  if (currentOrg) {
    checks.push({
      key: "createPool",
      action: "agent:createFloatingIPPool",
      node: { type: "organization", id: currentOrg.id },
    });
  }
  const { permissions } = usePermissions(checks);

  const searchText = useCallback(
    (address: FloatingIP) =>
      `${address.address} ${address.fixedIP ?? ""} ${address.networkName ?? ""} ${
        projectVMs.find((vm) => vm.id === address.vmId)?.name ?? ""
      } ${
        (loadBalancersQuery.data ?? []).find(
          (item) => item.id === address.loadBalancerId
        )?.name ?? ""
      }`,
    [projectVMs, loadBalancersQuery.data]
  );
  const list = useLabeledResourceList(floatingIPs, searchText);
  const close = () => setDialog(null);
  const refresh = () => void invalidate();

  return (
    <PageShell>
      <PageHeader
        title="Floating IPs"
        description={
          currentProject
            ? `Public addresses in ${currentProject.name}`
            : "Public addresses you can move between VMs and load balancers"
        }
        actions={
          permissions.allocate && (
            <Button onClick={() => setDialog({ kind: "allocate" })}>
              <Plus />
              Allocate Floating IP
            </Button>
          )
        }
      />

      <QueryErrorNotice
        resource="floating IPs"
        error={floatingIPsQuery.error}
        hasData={floatingIPsQuery.data !== undefined}
        onRetry={() => void floatingIPsQuery.refetch()}
      />
      <QueryErrorNotice
        resource="virtual machines"
        error={vmsQuery.error}
        hasData={vmsQuery.data !== undefined}
        onRetry={() => void vmsQuery.refetch()}
      />
      <QueryErrorNotice
        resource="load balancers"
        error={loadBalancersQuery.error}
        hasData={loadBalancersQuery.data !== undefined}
        onRetry={() => void loadBalancersQuery.refetch()}
      />

      <Card>
        <CardContent>
          {!projectsLoading && !currentProject ? (
            <ProjectRequiredState resource="Floating IPs" />
          ) : (
            <>
              <ResourceListControls label="floating IPs" {...list.controls} />
              <FloatingIPTable
                floatingIPs={list.pageItems}
                allItems={list.filteredItems}
                pools={pools}
                vms={projectVMs}
                loadBalancers={loadBalancers}
                isLoading={floatingIPsQuery.isLoading || projectsLoading}
                onAttach={(address) => setDialog({ kind: "attach", address })}
                onChanged={refresh}
              />
            </>
          )}
        </CardContent>
      </Card>

      {(permissions.createPool || pools.length > 0 || poolsQuery.error) && (
        <Card>
          <CardHeader>
            <CardTitle
              className="text-lg font-semibold"
              info="Public ranges that floating IPs are allocated from."
            >
              Address Pools ({pools.length})
            </CardTitle>
            {permissions.createPool && (
              <CardAction>
                <Button
                  variant="outline"
                  onClick={() => setDialog({ kind: "pool" })}
                >
                  <Plus />
                  Create Address Pool
                </Button>
              </CardAction>
            )}
          </CardHeader>
          <CardContent className="space-y-4">
            <QueryErrorNotice
              resource="address pools"
              error={poolsQuery.error}
              hasData={poolsQuery.data !== undefined}
              onRetry={() => void poolsQuery.refetch()}
            />
            <QueryErrorNotice
              resource="sites"
              error={sitesQuery.error ?? visibleSitesQuery.error}
              hasData={
                sitesQuery.data !== undefined &&
                visibleSitesQuery.data !== undefined
              }
              onRetry={() => {
                void sitesQuery.refetch();
                void visibleSitesQuery.refetch();
              }}
            />
            <FloatingIPPoolTable
              pools={pools}
              sites={visibleSites}
              isLoading={poolsQuery.isLoading}
              onEdit={(pool) => setDialog({ kind: "pool", pool })}
              onDeleted={refresh}
            />
          </CardContent>
        </Card>
      )}

      {dialog?.kind === "allocate" && currentProject && (
        <AllocateFloatingIPDialog
          pools={pools}
          projectId={currentProject.id}
          projectName={currentProject.name}
          onClose={close}
          onSaved={refresh}
        />
      )}
      {dialog?.kind === "attach" && (
        <AttachFloatingIPDialog
          address={dialog.address}
          vms={projectVMs}
          loadBalancers={attachableLoadBalancers(dialog.address, {
            loadBalancers,
            networks,
            pools,
            floatingIPs,
          })}
          onClose={close}
          onSaved={refresh}
        />
      )}
      {dialog?.kind === "pool" && currentOrg && (
        <FloatingIPPoolDialog
          pool={dialog.pool}
          sites={dialog.pool ? visibleSites : (sitesQuery.data ?? [])}
          organizationId={currentOrg.id}
          onClose={close}
          onSaved={refresh}
        />
      )}
    </PageShell>
  );
}
