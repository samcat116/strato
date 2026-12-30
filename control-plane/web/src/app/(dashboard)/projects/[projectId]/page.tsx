"use client";

import { useParams } from "next/navigation";
import { Card, CardContent } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { DetailPageHeader, DetailPageShell } from "@/components/ui/detail-page-shell";
import { MetadataCard, metadataTargets } from "@/components/metadata";
import { PlaceAccess } from "@/components/policies";
import { ProjectObjectStorageCard } from "@/components/projects/project-object-storage-card";
import { ProjectUsageCard } from "@/components/projects/project-usage-card";
import { useProject } from "@/lib/hooks";

export default function ProjectDetailPage() {
  const params = useParams();
  const projectId = params.projectId as string;

  const {
    data: project,
    isLoading,
    error: projectError,
    refetch: refetchProject,
  } = useProject(projectId);

  return (
    <DetailPageShell>
      <DetailPageHeader
        backHref="/projects"
        backLabel="Back to Projects"
        title={
          isLoading ? (
            <Skeleton className="h-8 w-48 bg-muted" />
          ) : (
            project?.name ?? "Project"
          )
        }
        description={project?.description || undefined}
      />

      <QueryErrorNotice
        resource="project"
        error={projectError}
        hasData={project !== undefined}
        onRetry={() => void refetchProject()}
      />

      {isLoading ? (
        <Card className="bg-card border-border">
          <CardContent className="py-8">
            <Skeleton className="h-24 w-full bg-muted" />
          </CardContent>
        </Card>
      ) : project ? (
        <>
          <ProjectUsageCard projectId={projectId} />
          <ProjectObjectStorageCard projectId={projectId} />
          <MetadataCard target={metadataTargets.project(project)} />
          <PlaceAccess type="project" id={projectId} />
        </>
      ) : null}
    </DetailPageShell>
  );
}
