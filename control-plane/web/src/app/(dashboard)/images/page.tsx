"use client";

import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { ResourceListControls, useResourceList } from "@/components/ui/resource-list-controls";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { ProjectRequiredState } from "@/components/ui/project-required-state";
import { ImageTable, UploadImageDialog } from "@/components/images";
import { useImages, useInvalidateImages } from "@/lib/hooks/use-images";
import { useProjectContext } from "@/providers";
import { usePermissions } from "@/lib/hooks";

export default function ImagesPage() {
  // Images are scoped to the project selected in the header switcher.
  const {
    currentProject,
    isLoading: projectsLoading,
  } = useProjectContext();

  const projectId = currentProject?.id || "";
  const imagesQuery = useImages(projectId || undefined);
  const { data: images, isLoading: imagesLoading } = imagesQuery;
  const invalidateImages = useInvalidateImages(projectId);
  const { permissions } = usePermissions(projectId ? [{ key: "create", action: "image:create", node: { type: "project", id: projectId } }] : []);
  const list = useResourceList(images ?? [], (image) => `${image.name} ${image.description ?? ""} ${image.filename ?? ""} ${image.status}`);

  return (
    <PageShell>
      <PageHeader
        title="Images"
        description={
          currentProject
            ? `Disk images in ${currentProject.name}`
            : "Manage disk images for virtual machines"
        }
        actions={
          projectId &&
          permissions.create && (
            <UploadImageDialog
              projectId={projectId}
              onSuccess={invalidateImages}
            />
          )
        }
      />

      <QueryErrorNotice
        resource="images"
        error={imagesQuery.error}
        hasData={imagesQuery.data !== undefined}
        onRetry={() => void imagesQuery.refetch()}
      />

      <Card className="bg-card border-border">
        <CardHeader>
          <CardTitle className="text-lg font-semibold text-foreground">
            {projectsLoading
              ? "Loading project…"
              : currentProject
                ? `${currentProject.name} Images (${images?.length ?? 0})`
                : "Images"}
          </CardTitle>
        </CardHeader>
        <CardContent>
          {!projectsLoading && !currentProject ? (
            <ProjectRequiredState resource="Images" />
          ) : (
            <>
              <ResourceListControls label="images" query={list.query} onQueryChange={list.setQuery} page={list.page} onPageChange={list.setPage} totalPages={list.totalPages} filteredCount={list.filteredCount} totalCount={list.totalCount} pageSize={list.pageSize} />
              <ImageTable
                images={list.pageItems}
                projectId={projectId}
                isLoading={imagesLoading || projectsLoading}
                onRefresh={invalidateImages}
              />
            </>
          )}
        </CardContent>
      </Card>
    </PageShell>
  );
}
