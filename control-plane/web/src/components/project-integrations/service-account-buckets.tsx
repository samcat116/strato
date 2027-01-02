"use client";

import { useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { CopyableCode } from "@/components/ui/copyable-code";
import { NativeSelect } from "@/components/ui/native-select";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { serviceAccountsApi, type ServiceAccount } from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import { useBuckets } from "@/lib/hooks/use-object-storage";
import { confirmAction } from "@/providers/confirmation-provider";
import { bucketWorkflow } from "./bucket-workflow";

export function ServiceAccountBuckets({
  account, canManage,
}: { account: ServiceAccount; canManage: boolean }) {
  const [bucket, setBucket] = useState("");
  const [write, setWrite] = useState(false);
  const options = useBuckets(canManage ? account.projectId : undefined);
  const client = useQueryClient();
  const queryKey = ["service-account-buckets", account.id];
  const sites = useQuery({
    queryKey,
    queryFn: ({ signal }) => serviceAccountsApi.buckets(account.id, signal),
    refetchInterval: ({ state }) =>
      state.data?.some((site) => site.status !== "ready") ? 3000 : 30000,
  });
  const change = useMutation({
    mutationFn: ({ id, remove }: { id: string; remove: boolean }) =>
      remove
        ? serviceAccountsApi.revokeBucket(account.id, id)
        : serviceAccountsApi.grantBucket(account.id, id, write ? "readWrite" : "read"),
    onSuccess: (data) => {
      client.setQueryData(queryKey, data);
      setBucket("");
      setWrite(false);
      toast.success("Bucket access updated");
    },
    onError: (error) => toast.error(errorMessage(error, "Could not change bucket access")),
  });

  return (
    <section className="space-y-3">
      <h3 className="font-medium">Bucket access</h3>
      <p className="text-sm text-muted-foreground">
        Only registered SPIFFE identities in this installation can use these grants.
        Refresh the role ARN after changing registrations or removing a grant.
      </p>
      <QueryErrorNotice resource="bucket grants" error={sites.error}
        hasData={!!sites.data} onRetry={() => void sites.refetch()} />
      {canManage && (
        <div className="flex flex-wrap items-center gap-2">
          <NativeSelect aria-label="Bucket" value={bucket}
            onChange={(event) => setBucket(event.target.value)}>
            <option value="">Choose a bucket</option>
            {options.data?.filter((item) => item.status !== "deleting").map((item) =>
              <option key={item.id} value={item.id}>{item.name} · {item.siteId}</option>
            )}
          </NativeSelect>
          <label className="flex items-center gap-2 text-sm">
            <input type="checkbox" checked={write} onChange={(event) => setWrite(event.target.checked)} />
            Allow writes and deletes
          </label>
          <Button size="sm" disabled={!bucket || change.isPending}
            onClick={() => change.mutate({ id: bucket, remove: false })}>
            Set access
          </Button>
        </div>
      )}
      {sites.data?.length === 0 && <p className="text-sm">No bucket grants.</p>}
      {sites.data?.map((site) => (
        <div key={site.siteId} className="space-y-2 rounded-lg border p-3">
          <p className="text-sm">{site.endpoint} · {site.status}</p>
          {site.lastError && <p role="alert">{site.lastError}</p>}
          {site.buckets.map((item) => (
            <div key={item.id} className="flex items-center justify-between gap-2 text-sm">
              {item.name ?? item.id} · {item.access === "read" ? "Read" : "Read and write"}
              {canManage && (
                <Button variant="outline" size="sm" disabled={change.isPending} onClick={async () => {
                  if (await confirmAction({
                    title: "Revoke bucket access",
                    description: "Removing this grant also changes the role ARN for remaining buckets at this site.",
                    confirmLabel: "Revoke",
                  })) change.mutate({ id: item.id, remove: true });
                }}>Revoke</Button>
              )}
            </div>
          ))}
          {site.status === "ready" && (
            <CopyableCode label="AWS SDK environment" value={bucketWorkflow(site)}
              copyLabel="Copy AWS environment" toastMessage="AWS environment copied" wrap />
          )}
        </div>
      ))}
    </section>
  );
}
