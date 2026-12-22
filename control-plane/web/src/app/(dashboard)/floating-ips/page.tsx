"use client";

import { useState } from "react";
import { Plus } from "lucide-react";

import {
  AllocateFloatingIPDialog,
  AttachFloatingIPDialog,
  FloatingIPPoolDialog,
  FloatingIPPoolTable,
  FloatingIPTable,
} from "@/components/floating-ips";
import { Button } from "@/components/ui/button";
import {
  Card,
  CardAction,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { ProjectRequiredState } from "@/components/ui/project-required-state";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  ResourceListControls,
  useResourceList,
} from "@/components/ui/resource-list-controls";
import type { FloatingIP, FloatingIPPool } from "@/lib/api/platform-services";
import { usePermissions, useSites, useVMs } from "@/lib/hooks";
import {
  useFloatingIPPools,
  useFloatingIPs,
  useInvalidateFloatingIPs,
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
  const { data: sites = [] } = useSites();
  const { data: vms = [] } = useVMs();
  const projectVMs = vms.filter((vm) => vm.projectId === projectId);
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
      action: "agent:manage",
      node: { type: "organization", id: currentOrg.id },
    });
  }
  const { permissions } = usePermissions(checks);

  const list = useResourceList(
    floatingIPs,
    (address) =>
      `${address.address} ${address.fixedIP ?? ""} ${address.networkName ?? ""} ${
        projectVMs.find((vm) => vm.id === address.vmId)?.name ?? ""
      }`
  );
  const close = () => setDialog(null);
  const refresh = () => void invalidate();

  return (
    <PageShell>
      <PageHeader
        title="Floating IPs"
        description={
          currentProject
            ? `Public addresses in ${currentProject.name}`
            : "Public addresses you can move between VMs"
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

      <Card>
        <CardHeader>
          <CardTitle className="text-lg font-semibold">
            {projectsLoading
              ? "Loading project…"
              : currentProject
                ? `${currentProject.name} Floating IPs (${floatingIPs.length})`
                : "Floating IPs"}
          </CardTitle>
        </CardHeader>
        <CardContent>
          {!projectsLoading && !currentProject ? (
            <ProjectRequiredState resource="Floating IPs" />
          ) : (
            <>
              <ResourceListControls label="floating IPs" {...list.controls} />
              <FloatingIPTable
                floatingIPs={list.pageItems}
                pools={pools}
                vms={projectVMs}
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
            <CardTitle className="text-lg font-semibold">
              Address Pools ({pools.length})
            </CardTitle>
            <CardDescription>
              Public ranges that floating IPs are allocated from.
            </CardDescription>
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
            <FloatingIPPoolTable
              pools={pools}
              sites={sites}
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
          onClose={close}
          onSaved={refresh}
        />
      )}
      {dialog?.kind === "pool" && currentOrg && (
        <FloatingIPPoolDialog
          pool={dialog.pool}
          sites={sites}
          organizationId={currentOrg.id}
          onClose={close}
          onSaved={refresh}
        />
      )}
    </PageShell>
  );
}
