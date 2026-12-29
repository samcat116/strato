"use client";

import { useState } from "react";
import { Plus, Trash2 } from "lucide-react";
import { useQueryClient } from "@tanstack/react-query";
import { toast } from "sonner";

import { ObjectStorageStatus } from "@/components/object-storage/status-badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { CopyableCode } from "@/components/ui/copyable-code";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { InfoTip } from "@/components/ui/info-tip";
import { NativeSelect } from "@/components/ui/native-select";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { vmBucketsApi, type Bucket, type VMBucketAccess } from "@/lib/api/object-storage";
import { errorMessage } from "@/lib/errors";
import { useBuckets, useVMBucketAccess } from "@/lib/hooks/use-object-storage";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { confirmAction } from "@/providers/confirmation-provider";
import type { VM } from "@/types/api";

type Access = VMBucketAccess["buckets"][number]["access"];

/** The buckets that a VM can use without an access key. Hidden in projects without buckets. */
export function VMBucketsCard({ vm }: { vm: VM }) {
  const isPossible = vm.hypervisorType === "qemu";
  const { data: buckets = [] } = useBuckets(isPossible ? vm.projectId : undefined);
  const { data: access, isLoading } = useVMBucketAccess(isPossible ? vm.id : undefined);
  const { permissions } = usePermissions([
    { key: "update", action: "vm:update", node: { type: "virtual_machine", id: vm.id } },
  ]);
  const queryClient = useQueryClient();
  const [adding, setAdding] = useState(false);
  const [busyId, setBusyId] = useState<string | null>(null);

  if (!isPossible || (buckets.length === 0 && !access?.status)) return null;

  const show = (next: VMBucketAccess) => queryClient.setQueryData(["vms", vm.id, "buckets"], next);
  const granted = access?.buckets ?? [];
  const usable = buckets.filter(
    (bucket) =>
      bucket.status !== "deleting" &&
      !granted.some(({ id }) => id === bucket.id) &&
      // A VM has one endpoint, so all its buckets are at one site.
      (granted.length === 0 || bucket.siteId === access?.siteId)
  );

  const remove = async (id: string, name: string) => {
    const confirmed = await confirmAction({
      title: "Remove bucket access",
      description: `Take ${name} away from ${vm.name}? Programs in the VM that use the bucket stop working.`,
      confirmLabel: "Remove",
    });
    if (!confirmed) return;
    setBusyId(id);
    try {
      show(await vmBucketsApi.remove(vm.id, id));
      toast.success(`Removing ${name} from ${vm.name}`);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to remove bucket access"));
    } finally {
      setBusyId(null);
    }
  };

  return (
    <Card className="bg-card border-border">
      <CardHeader className="flex flex-row items-center justify-between space-y-0">
        <CardTitle className="flex items-center gap-2 text-lg font-semibold text-foreground">
          Buckets
          <InfoTip label="bucket access">
            AWS SDKs in this VM can use these buckets without an access key. They get temporary
            credentials from the VM&apos;s instance metadata.
          </InfoTip>
        </CardTitle>
        {permissions.update && (
          <Button
            size="sm"
            variant="outline"
            disabled={usable.length === 0}
            onClick={() => setAdding(true)}
          >
            <Plus className="h-4 w-4" />
            Add Bucket
          </Button>
        )}
      </CardHeader>
      <CardContent className="space-y-4">
        {access?.status && <ObjectStorageStatus item={{ ...access, status: access.status }} notes={[access.issue]} />}
        <ResourceTable
          columns={["Name", "Access"]}
          isLoading={isLoading}
          isEmpty={granted.length === 0}
          emptyMessage="This VM has no access to buckets."
          hasActions={permissions.update}
        >
          {granted.map((bucket) => {
            const name = bucket.name ?? "Hidden bucket";
            return (
              <TableRow key={bucket.id}>
                <TableCell className="font-medium">{name}</TableCell>
                <TableCell className="text-foreground/80">
                  {bucket.access === "readWrite" ? "Read and write" : "Read"}
                </TableCell>
                {permissions.update && (
                  <TableCell className="text-right">
                    <RowAction
                      icon={Trash2}
                      destructive
                      label={`Remove ${name}`}
                      title="Remove access"
                      busy={busyId === bucket.id}
                      onClick={() => void remove(bucket.id, name)}
                    />
                  </TableCell>
                )}
              </TableRow>
            );
          })}
        </ResourceTable>
        {access?.endpoint && granted.length > 0 && (
          <CopyableCode
            label="In the VM"
            value={`export AWS_ENDPOINT_URL_S3=${access.endpoint} AWS_REGION=us-east-1`}
            copyLabel="Copy environment variables"
            toastMessage="Environment variables copied to clipboard"
          />
        )}
      </CardContent>
      {adding && (
        <AddBucketDialog vm={vm} buckets={usable} onClose={() => setAdding(false)} onSaved={show} />
      )}
    </Card>
  );
}

function AddBucketDialog({
  vm,
  buckets,
  onClose,
  onSaved,
}: {
  vm: VM;
  buckets: Bucket[];
  onClose: () => void;
  onSaved: (access: VMBucketAccess) => void;
}) {
  const [bucketId, setBucketId] = useState("");
  const [access, setAccess] = useState<Access>("read");
  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={`Add Bucket to ${vm.name}`}
      description="Everyone who can sign in to the VM can then use the bucket."
      submitLabel="Add Bucket"
      pendingLabel="Adding…"
      disabled={!bucketId}
      onSubmit={async () => onSaved(await vmBucketsApi.set(vm.id, bucketId, access))}
      successMessage="Bucket added"
      errorFallback="Failed to add bucket"
    >
      <Field id="vm-bucket" label="Bucket">
        <NativeSelect
          id="vm-bucket"
          value={bucketId}
          onChange={(event) => setBucketId(event.target.value)}
          required
        >
          <option value="">Select a bucket</option>
          {buckets.map(({ id, name }) => (
            <option key={id} value={id}>
              {name}
            </option>
          ))}
        </NativeSelect>
      </Field>
      <Field id="vm-bucket-access" label="Access">
        <NativeSelect
          id="vm-bucket-access"
          value={access}
          onChange={(event) => setAccess(event.target.value as Access)}
        >
          <option value="read">Read objects</option>
          <option value="readWrite">Read, write and delete objects</option>
        </NativeSelect>
      </Field>
    </FormDialog>
  );
}
