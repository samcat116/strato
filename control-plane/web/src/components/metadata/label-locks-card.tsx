"use client";

import { useState } from "react";
import { Lock, LockOpen } from "lucide-react";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { Card, CardAction, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { errorMessage } from "@/lib/errors";
import { useLabelKeys } from "@/lib/hooks/use-label-keys";
import {
  useLabelLocks,
  useLockLabel,
  useUnlockLabel,
  type LabelLock,
} from "@/lib/hooks/use-label-locks";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { confirmAction } from "@/providers/confirmation-provider";

/**
 * The labels that are locked in an organization, or the ones that count in one
 * of its folders.
 */
export function LabelLocksCard({
  organizationId,
  folder,
}: {
  organizationId: string;
  /** The folder this is about, and the ones above it. */
  folder?: { id: string; name: string; ancestorIds: string[] };
}) {
  const [locking, setLocking] = useState(false);
  const query = useLabelLocks(organizationId);
  const unlock = useUnlockLabel(organizationId);
  const { permissions } = usePermissions([
    {
      key: "lock",
      action: "label:manage",
      node: folder
        ? { type: "organizational_unit", id: folder.id }
        : { type: "organization", id: organizationId },
    },
  ]);
  const places = folder && [organizationId, folder.id, ...folder.ancestorIds];
  const locks = (query.data ?? []).filter(({ place }) => places?.includes(place.id) ?? true);

  const handleUnlock = async (lock: LabelLock) => {
    const confirmed = await confirmAction({
      title: "Unlock label",
      description: `Unlock "${lock.key}" at ${lock.place.name}? Whoever may change labels on something below it can then change this one too, also where an access rule depends on it.`,
      confirmLabel: "Unlock",
    });
    if (!confirmed) return;
    try {
      await unlock.mutateAsync(lock.id);
      toast.success(`Label "${lock.key}" unlocked`);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to unlock the label"));
    }
  };

  return (
    <Card>
      <CardHeader>
        <CardTitle
          className="text-lg font-semibold"
          info="Below the place where a label is locked, setting, changing or removing it takes the permission to change labels at that place. Lock the labels that access rules depend on. Copies keep them."
        >
          Locked Labels
        </CardTitle>
        {permissions.lock && (
          <CardAction>
            <Button variant="outline" size="sm" onClick={() => setLocking(true)}>
              <Lock className="h-4 w-4" />
              Lock Label
            </Button>
          </CardAction>
        )}
      </CardHeader>
      <CardContent className="space-y-4">
        <QueryErrorNotice
          resource="locked labels"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        {(!query.isError || query.data) && (
          <ResourceTable
            columns={["Label", "Locked At"]}
            isLoading={query.isLoading}
            isEmpty={locks.length === 0}
            emptyMessage="No labels are locked here."
          >
            {locks.map((lock) => (
              <TableRow key={lock.id}>
                <TableCell className="font-mono break-all whitespace-normal">{lock.key}</TableCell>
                <TableCell className="text-foreground/80">
                  {lock.place.name}
                  {lock.place.type === "organizational_unit" && " (folder)"}
                </TableCell>
                <TableCell className="text-right">
                  {lock.canManage && (
                    <RowAction
                      icon={LockOpen}
                      label={`Unlock ${lock.key}`}
                      title="Unlock"
                      onClick={() => void handleUnlock(lock)}
                      busy={unlock.isPending && unlock.variables === lock.id}
                    />
                  )}
                </TableCell>
              </TableRow>
            ))}
          </ResourceTable>
        )}
      </CardContent>
      {locking && (
        <LockLabelDialog
          organizationId={organizationId}
          folder={folder}
          onOpenChange={setLocking}
        />
      )}
    </Card>
  );
}

function LockLabelDialog({
  organizationId,
  folder,
  onOpenChange,
}: {
  organizationId: string;
  folder?: { id: string; name: string };
  onOpenChange: (open: boolean) => void;
}) {
  const [key, setKey] = useState("");
  const lock = useLockLabel(organizationId);
  const suggestions = useLabelKeys({
    type: "organization",
    id: organizationId,
    folderId: folder?.id,
  }).filter(({ locks = [] }) => locks.length === 0);

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Lock Label"
      description={`Only people who may change labels ${
        folder ? `on the folder ${folder.name}` : "on the whole organization"
      } can then set, change or remove it on anything below. Labels already set stay as they are.`}
      submitLabel="Lock Label"
      pendingLabel="Locking…"
      disabled={!key}
      successMessage={`Label "${key}" locked`}
      errorFallback="Failed to lock the label"
      onSubmit={() => lock.mutateAsync({ key, folderId: folder?.id })}
    >
      <Field id="lock-label-key" label="Label Key">
        <Input
          id="lock-label-key"
          value={key}
          onChange={(event) => setKey(event.target.value)}
          list="lock-label-keys"
          placeholder="team"
          autoComplete="off"
          className="font-mono"
          required
          autoFocus
        />
        <datalist id="lock-label-keys">
          {suggestions.map((suggestion) => (
            <option
              key={suggestion.key}
              value={suggestion.key}
              label={suggestion.usedInRules ? `${suggestion.key} (used by access rules)` : undefined}
            />
          ))}
        </datalist>
      </Field>
    </FormDialog>
  );
}
