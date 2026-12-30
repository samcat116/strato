"use client";

import { useParams } from "next/navigation";

import {
  FolderContentsCard,
  flattenFolders,
} from "@/components/folders";
import { LabelLocksCard, MetadataCard, metadataTargets } from "@/components/metadata";
import { PlaceAccess } from "@/components/policies";
import {
  DetailPageHeader,
  DetailPageLoading,
  DetailPageMissing,
  DetailPageShell,
} from "@/components/ui/detail-page-shell";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { useHierarchy } from "@/lib/hooks";
import { useOrganization } from "@/providers";

export default function FolderDetailPage() {
  const { folderId } = useParams<{ folderId: string }>();
  const { currentOrg, isLoading: orgLoading } = useOrganization();
  const query = useHierarchy(currentOrg?.id);
  const organization = query.data?.organization;
  const row = flattenFolders(organization).find(
    (candidate) => candidate.folder.id.toLowerCase() === folderId.toLowerCase()
  );

  if (orgLoading || query.isLoading) return <DetailPageLoading />;
  if (query.data && !row) {
    return (
      <DetailPageMissing
        message="This folder does not exist in the current organization, or you do not have access to it."
        backHref="/projects"
        backLabel="Back to Projects"
      />
    );
  }

  return (
    <DetailPageShell>
      <DetailPageHeader
        backHref="/projects"
        backLabel="Back to Projects"
        title={row?.folder.name ?? "Folder"}
        description={
          row && [row.ancestors.length > 0 && row.path, row.folder.description]
            .filter(Boolean)
            .join(" · ")
        }
      />
      <QueryErrorNotice
        resource="folder"
        error={query.error}
        hasData={query.data !== undefined}
        onRetry={() => void query.refetch()}
      />
      {row && currentOrg && (
        <>
          <FolderContentsCard folder={row.folder} />
          <MetadataCard target={metadataTargets.folder(currentOrg.id)(row.folder)} />
          <LabelLocksCard
            organizationId={currentOrg.id}
            folder={{
              id: row.folder.id,
              name: row.folder.name,
              ancestorIds: row.ancestors.map(({ id }) => id),
            }}
          />
          <PlaceAccess type="organizational_unit" id={row.folder.id} />
        </>
      )}
    </DetailPageShell>
  );
}
