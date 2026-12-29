"use client";

import { Card, CardContent } from "@/components/ui/card";
import { ResourceListControls, useLabeledResourceList } from "@/components/ui/resource-list-controls";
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
  const list = useLabeledResourceList(images ?? [], (image) => `${image.name} ${image.description ?? ""} ${image.filename ?? ""} ${image.status}`);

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
        <CardContent>
          {!projectsLoading && !currentProject ? (
            <ProjectRequiredState resource="Images" />
          ) : (
            <>
              <ResourceListControls label="images" {...list.controls} />
              <ImageTable
                images={list.pageItems}
                allItems={list.filteredItems}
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
