"use client";

import { useMemo, useState } from "react";
import { Plus } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useResourceList } from "@/components/ui/resource-list-controls";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { SandboxTable, CreateSandboxDialog } from "@/components/sandboxes";
import { useSandboxes, useInvalidateSandboxes, usePermissions } from "@/lib/hooks";
import { useProjectContext } from "@/providers";

export default function SandboxesPage() {
  const [createOpen, setCreateOpen] = useState(false);
  const sandboxesQuery = useSandboxes();
  const { data: sandboxes = [], isLoading } = sandboxesQuery;
  const invalidateSandboxes = useInvalidateSandboxes();

  // Scope the list to the project selected in the header switcher, mirroring
  // the VMs page: an active project narrows to its sandboxes; otherwise all.
  const { currentProject } = useProjectContext();
  const { permissions } = usePermissions(
    currentProject
      ? [{ key: "create", action: "sandbox:create", node: { type: "project", id: currentProject.id } }]
      : []
  );
  const scopedSandboxes = useMemo(() => {
    if (!currentProject) return sandboxes;
    return sandboxes.filter((s) => s.projectId === currentProject.id);
  }, [sandboxes, currentProject]);
  const list = useResourceList(scopedSandboxes, (sandbox) => `${sandbox.name} ${sandbox.image} ${sandbox.environment} ${sandbox.status}`);

  return (
    <PageShell>
      <PageHeader
        title="Sandboxes"
        description={
          currentProject
            ? `Sandboxes in ${currentProject.name}`
            : "OCI-image microVMs for short-lived workloads"
        }
        actions={
          permissions.create && (
            <Button onClick={() => setCreateOpen(true)}>
              <Plus />
              Create Sandbox
            </Button>
          )
        }
      />

      <QueryErrorNotice
        resource="sandboxes"
        error={sandboxesQuery.error}
        hasData={sandboxesQuery.data !== undefined}
        onRetry={() => void sandboxesQuery.refetch()}
      />

      {/* Sandbox List */}
      <Card className="bg-card border-border">
        <CardHeader>
          <CardTitle className="text-lg font-semibold text-foreground">
            {currentProject ? currentProject.name : "All"} Sandboxes (
            {scopedSandboxes.length})
          </CardTitle>
        </CardHeader>
        <CardContent>
          <ResourceListControls label="sandboxes" query={list.query} onQueryChange={list.setQuery} page={list.page} onPageChange={list.setPage} totalPages={list.totalPages} filteredCount={list.filteredCount} totalCount={list.totalCount} pageSize={list.pageSize} />
          <SandboxTable
            sandboxes={list.pageItems}
            isLoading={isLoading}
            onRefresh={invalidateSandboxes}
          />
        </CardContent>
      </Card>

      {/* Create Sandbox Dialog */}
      <CreateSandboxDialog
        open={createOpen}
        onOpenChange={setCreateOpen}
        onCreated={invalidateSandboxes}
      />
    </PageShell>
  );
}
