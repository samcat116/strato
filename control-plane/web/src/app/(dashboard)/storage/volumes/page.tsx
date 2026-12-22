"use client";

import { useState } from "react";
import { Plus } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useResourceList } from "@/components/ui/resource-list-controls";
import { ProjectRequiredState } from "@/components/ui/project-required-state";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { VolumeTable, CreateVolumeDialog } from "@/components/volumes";
import { useVMs, useVolumes, useInvalidateVolumes, usePermissions } from "@/lib/hooks";
import { useProjectContext } from "@/providers";

export default function VolumesPage() {
  const [createOpen, setCreateOpen] = useState(false);
  const { currentProject, isLoading: projectsLoading } = useProjectContext();
  const volumesQuery = useVolumes(currentProject?.id);
  const { data: volumes = [], isLoading } = volumesQuery;
  const { data: vms = [] } = useVMs();
  const invalidateVolumes = useInvalidateVolumes();
  const { permissions } = usePermissions(
    currentProject
      ? [{ key: "create", action: "volume:create", node: { type: "project", id: currentProject.id } }]
      : []
  );
  const list = useResourceList(volumes, (volume) => `${volume.name} ${volume.description ?? ""} ${volume.status} ${volume.volumeType}`);

  return (
    <PageShell>
      <PageHeader
        title="Volumes"
        description={
          currentProject
            ? `Volumes in ${currentProject.name}`
            : "Manage block storage volumes for your virtual machines"
        }
        actions={
          permissions.create && (
            <Button onClick={() => setCreateOpen(true)}>
              <Plus />
              Create Volume
            </Button>
          )
        }
      />

      <QueryErrorNotice
        resource="volumes"
        error={volumesQuery.error}
        hasData={volumesQuery.data !== undefined}
        onRetry={() => void volumesQuery.refetch()}
      />

      <Card className="bg-card border-border">
        <CardHeader>
          <CardTitle className="text-lg font-semibold text-foreground">
            {projectsLoading
              ? "Loading project…"
              : currentProject
                ? `${currentProject.name} Volumes (${volumes.length})`
                : "Volumes"
            }
          </CardTitle>
        </CardHeader>
        <CardContent>
          {!projectsLoading && !currentProject ? (
            <ProjectRequiredState resource="Volumes" />
          ) : (
            <>
              <ResourceListControls label="volumes" query={list.query} onQueryChange={list.setQuery} page={list.page} onPageChange={list.setPage} totalPages={list.totalPages} filteredCount={list.filteredCount} totalCount={list.totalCount} pageSize={list.pageSize} />
              <VolumeTable
                volumes={list.pageItems}
                vms={vms}
                isLoading={isLoading || projectsLoading}
                onRefresh={invalidateVolumes}
              />
            </>
          )}
        </CardContent>
      </Card>

      <CreateVolumeDialog
        open={createOpen}
        onOpenChange={setCreateOpen}
        onCreated={invalidateVolumes}
      />
    </PageShell>
  );
}
