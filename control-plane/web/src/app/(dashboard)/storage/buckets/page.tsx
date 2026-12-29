"use client";

import { useState } from "react";
import { Plus } from "lucide-react";

import {
  BucketFormDialog,
  BucketTable,
  CreateKeyDialog,
  EmptyBucketDialog,
  KeySecretDialog,
  KeyTable,
  RotateKeyDialog,
  SpaceDialog,
  SpaceTable,
} from "@/components/object-storage";
import { Button } from "@/components/ui/button";
import { Card, CardAction, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { ProjectRequiredState } from "@/components/ui/project-required-state";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useLabeledResourceList } from "@/components/ui/resource-list-controls";
import type { Bucket, ObjectStorageKey, ObjectStorageSpace } from "@/lib/api/object-storage";
import { usePermissions, useVisibleSites } from "@/lib/hooks";
import {
  useBuckets,
  useInvalidateObjectStorage,
  useObjectStorageKeys,
  useObjectStorageSpaces,
} from "@/lib/hooks/use-object-storage";
import { useProjectContext } from "@/providers";

type OpenDialog =
  | { kind: "bucket"; bucket?: Bucket }
  | { kind: "empty"; bucket: Bucket }
  | { kind: "space"; space?: ObjectStorageSpace }
  | { kind: "key" }
  | { kind: "rotate"; key: ObjectStorageKey }
  | { kind: "secret"; key: ObjectStorageKey };

const NO_BUCKETS: Bucket[] = [];
const bucketText = (bucket: Bucket) => bucket.name;

export default function BucketsPage() {
  const { currentProject, isLoading: projectsLoading } = useProjectContext();
  const projectId = currentProject?.id;
  const bucketsQuery = useBuckets(projectId);
  const buckets = bucketsQuery.data ?? NO_BUCKETS;
  const spacesQuery = useObjectStorageSpaces(projectId);
  const spaces = spacesQuery.data ?? [];
  const usableSpaces = spaces.filter(({ status }) => status !== "deleting");
  const keysQuery = useObjectStorageKeys(spaces);
  const { data: sites = [] } = useVisibleSites();
  const invalidate = useInvalidateObjectStorage();
  const [dialog, setDialog] = useState<OpenDialog | null>(null);
  const list = useLabeledResourceList(buckets, bucketText);

  const { permissions } = usePermissions(
    projectId
      ? (
          [
            ["createBucket", "bucket:create"],
            ["reserve", "objectstorage:reserve"],
            ["createKey", "objectstorage:createKey"],
            ["revokeKey", "objectstorage:revokeKey"],
          ] as const
        ).map(([key, action]) => ({ key, action, node: { type: "project" as const, id: projectId } }))
      : []
  );
  const close = () => setDialog(null);
  const refresh = () => void invalidate();
  const showSecret = (key: ObjectStorageKey) => {
    setDialog({ kind: "secret", key });
    refresh();
  };
  /** The form closes itself once it is through, by when the secret is showing. */
  const closeForm = () =>
    setDialog((current) => (current?.kind === "secret" ? current : null));
  const hasSpaces = spaces.length > 0;

  return (
    <PageShell>
      <PageHeader
        title="Buckets"
        description={
          currentProject ? `S3 object storage in ${currentProject.name}` : "S3 object storage"
        }
        actions={
          permissions.createBucket &&
          hasSpaces && (
            <Button
              onClick={() => setDialog({ kind: "bucket" })}
              disabled={usableSpaces.length === 0}
              title={usableSpaces.length === 0 ? "Reserve space first" : undefined}
            >
              <Plus />
              Create Bucket
            </Button>
          )
        }
      />

      <QueryErrorNotice
        resource="buckets"
        error={bucketsQuery.error}
        hasData={bucketsQuery.data !== undefined}
        onRetry={() => void bucketsQuery.refetch()}
      />
      <QueryErrorNotice
        resource="reserved space"
        error={spacesQuery.error}
        hasData={spacesQuery.data !== undefined}
        onRetry={() => void spacesQuery.refetch()}
      />

      {!projectsLoading && !currentProject ? (
        <Card>
          <CardContent>
            <ProjectRequiredState resource="Buckets" />
          </CardContent>
        </Card>
      ) : (
        <>
          {/* Without space there is nothing to see or do here yet. */}
          {(hasSpaces || buckets.length > 0 || spacesQuery.isLoading || projectsLoading) && (
            <Card>
              <CardContent>
                <ResourceListControls label="buckets" {...list.controls} />
                <BucketTable
                  buckets={list.pageItems}
                  allItems={list.filteredItems}
                  sites={sites}
                  isLoading={bucketsQuery.isLoading || projectsLoading}
                  emptyMessage={
                    buckets.length > 0
                      ? "No buckets match the current search and filter."
                      : "No buckets found. Create one to get started."
                  }
                  onEdit={(bucket) => setDialog({ kind: "bucket", bucket })}
                  onEmpty={(bucket) => setDialog({ kind: "empty", bucket })}
                  onChanged={refresh}
                />
              </CardContent>
            </Card>
          )}

          {hasSpaces && (
            <Card>
              <CardHeader>
                <CardTitle
                  className="text-lg font-semibold"
                  info="For S3 clients outside Strato. Each key opens only the buckets it was created for."
                >
                  Access Keys ({keysQuery.keys.length})
                </CardTitle>
                {permissions.createKey && (
                  <CardAction>
                    <Button
                      variant="outline"
                      onClick={() => setDialog({ kind: "key" })}
                      disabled={buckets.every(({ status }) => status === "deleting")}
                      title={buckets.length === 0 ? "Create a bucket first" : undefined}
                    >
                      <Plus />
                      Create Access Key
                    </Button>
                  </CardAction>
                )}
              </CardHeader>
              <CardContent className="space-y-4">
                <QueryErrorNotice
                  resource="access keys"
                  error={keysQuery.error}
                  hasData={keysQuery.hasData}
                  onRetry={keysQuery.refetch}
                />
                <KeyTable
                  keys={keysQuery.keys}
                  sites={sites}
                  isLoading={keysQuery.isLoading}
                  canCreate={!!permissions.createKey}
                  canRevoke={!!permissions.revokeKey}
                  onRotate={(key) => setDialog({ kind: "rotate", key })}
                  onChanged={refresh}
                />
              </CardContent>
            </Card>
          )}

          <Card>
            <CardHeader>
              <CardTitle
                className="text-lg font-semibold"
                info="What the project may store at each site. It counts against the project's quota, used or not."
              >
                Reserved Space
              </CardTitle>
              {permissions.reserve && (
                <CardAction>
                  <Button variant="outline" onClick={() => setDialog({ kind: "space" })}>
                    <Plus />
                    Reserve Space
                  </Button>
                </CardAction>
              )}
            </CardHeader>
            <CardContent>
              <SpaceTable
                spaces={spaces}
                buckets={buckets}
                sites={sites}
                isLoading={spacesQuery.isLoading || projectsLoading}
                canReserve={!!permissions.reserve}
                onEdit={(space) => setDialog({ kind: "space", space })}
                onChanged={refresh}
              />
            </CardContent>
          </Card>
        </>
      )}

      {dialog?.kind === "bucket" && projectId && (
        <BucketFormDialog
          bucket={dialog.bucket}
          projectId={projectId}
          spaces={usableSpaces}
          sites={sites}
          onClose={close}
          onSaved={refresh}
        />
      )}
      {dialog?.kind === "empty" && (
        <EmptyBucketDialog bucket={dialog.bucket} onClose={close} onSaved={refresh} />
      )}
      {dialog?.kind === "space" && currentProject?.id && (
        <SpaceDialog
          space={dialog.space}
          projectId={currentProject.id}
          projectName={currentProject.name}
          taken={spaces.map(({ siteId }) => siteId)}
          sites={sites}
          onClose={close}
          onSaved={refresh}
        />
      )}
      {dialog?.kind === "key" && projectId && (
        <CreateKeyDialog
          projectId={projectId}
          spaces={usableSpaces}
          buckets={buckets}
          sites={sites}
          onClose={closeForm}
          onCreated={showSecret}
        />
      )}
      {dialog?.kind === "rotate" && (
        <RotateKeyDialog accessKey={dialog.key} onClose={closeForm} onCreated={showSecret} />
      )}
      {dialog?.kind === "secret" && <KeySecretDialog accessKey={dialog.key} onClose={close} />}
    </PageShell>
  );
}
