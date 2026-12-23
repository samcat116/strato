"use client";

import { useState } from "react";
import { Plus } from "lucide-react";

import {
  LoadBalancerFormDialog,
  LoadBalancerTable,
  LoadBalancerTargetsDialog,
} from "@/components/load-balancers";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { ProjectRequiredState } from "@/components/ui/project-required-state";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  ResourceListControls,
  useResourceList,
} from "@/components/ui/resource-list-controls";
import type { LoadBalancer } from "@/lib/api/platform-services";
import { useNetworks, usePermissions, useVMs } from "@/lib/hooks";
import {
  useInvalidateLoadBalancers,
  useLoadBalancers,
} from "@/lib/hooks/use-networking-services";
import { useProjectContext } from "@/providers";

const searchText = (loadBalancer: LoadBalancer) =>
  `${loadBalancer.name} ${loadBalancer.vip} ${loadBalancer.logicalNetworkName ?? ""}`;

export default function LoadBalancersPage() {
  const { currentProject, isLoading: projectsLoading } = useProjectContext();
  const projectId = currentProject?.id;
  const query = useLoadBalancers(projectId);
  const { data: loadBalancers = [], isLoading } = query;
  const networksQuery = useNetworks(projectId);
  const { data: networks = [] } = networksQuery;
  const vmsQuery = useVMs();
  const { data: vms = [] } = vmsQuery;
  const invalidate = useInvalidateLoadBalancers();
  const [form, setForm] = useState<"create" | LoadBalancer | null>(null);
  // An id, not the object, so the dialog follows refreshed health and members.
  const [managedId, setManagedId] = useState<string | null>(null);
  const managed = loadBalancers.find((item) => item.id === managedId);

  const { permissions } = usePermissions(
    projectId
      ? [
          {
            key: "create",
            action: "loadbalancer:create",
            node: { type: "project", id: projectId },
          },
        ]
      : []
  );
  const list = useResourceList(loadBalancers, searchText);

  return (
    <PageShell>
      <PageHeader
        title="Load Balancers"
        description={
          currentProject
            ? `Load balancers in ${currentProject.name}`
            : "Distribute traffic across your services"
        }
        actions={
          permissions.create && (
            <Button onClick={() => setForm("create")}>
              <Plus />
              Create Load Balancer
            </Button>
          )
        }
      />

      <QueryErrorNotice
        resource="load balancers"
        error={query.error}
        hasData={query.data !== undefined}
        onRetry={() => void query.refetch()}
      />
      <QueryErrorNotice
        resource="networks"
        error={networksQuery.error}
        hasData={networksQuery.data !== undefined}
        onRetry={() => void networksQuery.refetch()}
      />
      <QueryErrorNotice
        resource="virtual machines"
        error={vmsQuery.error}
        hasData={vmsQuery.data !== undefined}
        onRetry={() => void vmsQuery.refetch()}
      />

      <Card>
        <CardHeader>
          <CardTitle className="text-lg font-semibold">
            {projectsLoading
              ? "Loading project…"
              : currentProject
                ? `${currentProject.name} Load Balancers (${loadBalancers.length})`
                : "Load Balancers"}
          </CardTitle>
        </CardHeader>
        <CardContent>
          {!projectsLoading && !currentProject ? (
            <ProjectRequiredState resource="Load balancers" />
          ) : (
            <>
              <ResourceListControls label="load balancers" {...list.controls} />
              <LoadBalancerTable
                loadBalancers={list.pageItems}
                isLoading={isLoading || projectsLoading}
                onEdit={setForm}
                onManage={(loadBalancer) => setManagedId(loadBalancer.id)}
                onDeleted={() => void invalidate()}
              />
            </>
          )}
        </CardContent>
      </Card>

      {form && currentProject && (
        <LoadBalancerFormDialog
          loadBalancer={form === "create" ? undefined : form}
          projectId={currentProject.id}
          projectName={currentProject.name}
          networks={networks}
          onClose={() => setForm(null)}
          onSaved={() => void invalidate()}
        />
      )}
      {managed && (
        <LoadBalancerTargetsDialog
          loadBalancer={managed}
          vms={vms.filter((vm) => vm.projectId === managed.projectId)}
          onClose={() => setManagedId(null)}
          onChanged={() => void invalidate()}
        />
      )}
    </PageShell>
  );
}
