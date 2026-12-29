"use client";

import { useParams } from "next/navigation";

import {
  FolderAccessSection,
  FolderContentsCard,
  flattenFolders,
} from "@/components/folders";
import { LabelLocksCard, MetadataCard, metadataTargets } from "@/components/metadata";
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
        backHref="/folders"
        backLabel="Back to Folders"
      />
    );
  }

  return (
    <DetailPageShell>
      <DetailPageHeader
        backHref="/folders"
        backLabel="Back to Folders"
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
          <FolderAccessSection
            organizationId={currentOrg.id}
            folderId={row.folder.id}
          />
        </>
      )}
    </DetailPageShell>
  );
}
