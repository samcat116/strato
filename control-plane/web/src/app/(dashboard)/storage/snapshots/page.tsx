"use client";

import { useState } from "react";
import { Plus } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useResourceList } from "@/components/ui/resource-list-controls";
import { ProjectRequiredState } from "@/components/ui/project-required-state";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { SnapshotTable, CreateSnapshotDialog } from "@/components/volumes";
import {
  useVolumes,
  useProjectVolumeSnapshots,
  useInvalidateVolumes,
  usePermissions,
} from "@/lib/hooks";
import { useProjectContext } from "@/providers";

export default function SnapshotsPage() {
  const [createOpen, setCreateOpen] = useState(false);
  const { currentProject, isLoading: projectsLoading } = useProjectContext();
  const volumesQuery = useVolumes(currentProject?.id);
  const snapshotsQuery = useProjectVolumeSnapshots(currentProject?.id);
  const { data: volumes = [], isLoading: volumesLoading } = volumesQuery;
  const { data: snapshots = [], isLoading: snapshotsLoading } = snapshotsQuery;
  const invalidateVolumes = useInvalidateVolumes();
  const { permissions } = usePermissions(
    volumes
      .filter((volume) => volume.id)
      .map((volume) => ({
        key: `snapshot_${volume.id}`,
        action: "volume:snapshot",
        node: { type: "volume", id: volume.id! },
      }))
  );
  const canCreateSnapshot = Object.values(permissions).some(Boolean);
  const list = useResourceList(snapshots, (snapshot) => `${snapshot.name} ${snapshot.description ?? ""} ${snapshot.status}`);

  return (
    <PageShell>
      <PageHeader
        title="Snapshots"
        description={
          currentProject
            ? `Volume snapshots in ${currentProject.name}`
            : "Point-in-time copies of your volumes"
        }
        actions={
          canCreateSnapshot && (
            <Button onClick={() => setCreateOpen(true)}>
              <Plus />
              Create Snapshot
            </Button>
          )
        }
      />

      <QueryErrorNotice
        resource="volume snapshots"
        error={snapshotsQuery.error ?? volumesQuery.error}
        hasData={
          snapshotsQuery.data !== undefined && volumesQuery.data !== undefined
        }
        onRetry={() => {
          void snapshotsQuery.refetch();
          void volumesQuery.refetch();
        }}
      />

      <Card className="bg-card border-border">
        <CardHeader>
          <CardTitle className="text-lg font-semibold text-foreground">
            {projectsLoading
              ? "Loading project…"
              : currentProject
                ? `${currentProject.name} Snapshots (${snapshots.length})`
                : "Snapshots"
            }
          </CardTitle>
        </CardHeader>
        <CardContent>
          {!projectsLoading && !currentProject ? (
            <ProjectRequiredState resource="Snapshots" />
          ) : (
            <>
              <ResourceListControls label="snapshots" query={list.query} onQueryChange={list.setQuery} page={list.page} onPageChange={list.setPage} totalPages={list.totalPages} filteredCount={list.filteredCount} totalCount={list.totalCount} pageSize={list.pageSize} />
              <SnapshotTable
                snapshots={list.pageItems}
                volumes={volumes}
                isLoading={volumesLoading || snapshotsLoading || projectsLoading}
                onRefresh={invalidateVolumes}
              />
            </>
          )}
        </CardContent>
      </Card>

      <CreateSnapshotDialog
        volumes={volumes}
        open={createOpen}
        onOpenChange={setCreateOpen}
        onSuccess={invalidateVolumes}
      />
    </PageShell>
  );
}
