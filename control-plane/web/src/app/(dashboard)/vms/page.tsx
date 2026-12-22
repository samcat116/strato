"use client";

import { useMemo, useState } from "react";
import Link from "next/link";
import { Plus, Terminal } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useResourceList } from "@/components/ui/resource-list-controls";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { VMTable, CreateVMDialog } from "@/components/vms";
import { useVMs, useInvalidateVMs, usePermissions } from "@/lib/hooks";
import { useProjectContext } from "@/providers";

export default function VMsPage() {
  const [createVMOpen, setCreateVMOpen] = useState(false);
  const vmsQuery = useVMs();
  const { data: vms = [], isLoading } = vmsQuery;
  const invalidateVMs = useInvalidateVMs();

  // Scope the list to the project selected in the header switcher. When a
  // project is active, only its VMs are shown; otherwise fall back to all.
  const { currentProject } = useProjectContext();
  const { permissions } = usePermissions(
    currentProject
      ? [{ key: "create", action: "vm:create", node: { type: "project", id: currentProject.id } }]
      : []
  );
  const scopedVMs = useMemo(() => {
    if (!currentProject) return vms;
    return vms.filter((vm) => vm.projectId === currentProject.id);
  }, [vms, currentProject]);
  const list = useResourceList(scopedVMs, (vm) => `${vm.name} ${vm.description ?? ""} ${vm.status}`);

  return (
    <PageShell>
      <PageHeader
        title="Virtual Machines"
        description={
          currentProject
            ? `VMs in ${currentProject.name}`
            : "Manage and monitor your virtual machines"
        }
        actions={
          <>
            <Button variant="outline" asChild>
              <Link href="/vms/run">
                <Terminal />
                Run Fleet Command
              </Link>
            </Button>
            {permissions.create && (
              <Button onClick={() => setCreateVMOpen(true)}>
                <Plus />
                Create VM
              </Button>
            )}
          </>
        }
      />

      <QueryErrorNotice
        resource="virtual machines"
        error={vmsQuery.error}
        hasData={vmsQuery.data !== undefined}
        onRetry={() => void vmsQuery.refetch()}
      />

      {/* VM List */}
      <Card className="bg-card border-border">
        <CardHeader>
          <CardTitle className="text-lg font-semibold text-foreground">
            {currentProject ? currentProject.name : "All"} Virtual Machines (
            {scopedVMs.length})
          </CardTitle>
        </CardHeader>
        <CardContent>
          <ResourceListControls label="virtual machines" query={list.query} onQueryChange={list.setQuery} page={list.page} onPageChange={list.setPage} totalPages={list.totalPages} filteredCount={list.filteredCount} totalCount={list.totalCount} pageSize={list.pageSize} />
          <VMTable
            vms={list.pageItems}
            isLoading={isLoading}
            onRefresh={invalidateVMs}
          />
        </CardContent>
      </Card>

      {/* Create VM Dialog */}
      <CreateVMDialog
        open={createVMOpen}
        onOpenChange={setCreateVMOpen}
        onCreated={invalidateVMs}
      />
    </PageShell>
  );
}
