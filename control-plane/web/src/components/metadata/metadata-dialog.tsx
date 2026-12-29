"use client";

import { useState } from "react";
import { useQueryClient, type QueryClient } from "@tanstack/react-query";
import { Tags } from "lucide-react";

import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { FormDialog } from "@/components/ui/form-dialog";
import { RowAction } from "@/components/ui/row-action";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { MetadataFields, MetadataPairs } from "./metadata-fields";
import type { MetadataTarget } from "./metadata-target";
import { useMetadataDraft } from "./use-metadata-draft";

export function invalidateMetadata(client: QueryClient, targets: MetadataTarget[]) {
  const keys = new Set(targets.flatMap((target) => target.queryKeys));
  return Promise.all(
    [...keys, "label-keys"].map((key) => client.invalidateQueries({ queryKey: [key] }))
  );
}

/** Shows a resource's labels and annotations, and edits what the user may. */
export function MetadataDialog({
  target,
  onClose,
  onSaved,
}: {
  target: MetadataTarget;
  onClose: () => void;
  onSaved?: () => void;
}) {
  const { permissions } = usePermissions([
    { key: "update", action: target.action, node: target.node },
    { key: "label", action: "label:manage", node: target.node },
  ]);
  return permissions.update || (target.labelsAlone && permissions.label) ? (
    <EditMetadataDialog
      target={target}
      mayAnnotate={permissions.update}
      onClose={onClose}
      onSaved={onSaved}
    />
  ) : (
    <Dialog open onOpenChange={(open) => !open && onClose()}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>Labels and Annotations</DialogTitle>
          <DialogDescription>{target.name}</DialogDescription>
        </DialogHeader>
        <MetadataPairs
          kind="labels"
          pairs={target.metadata.labels}
          note={target.labelsNote}
        />
        <MetadataPairs
          kind="annotations"
          pairs={target.metadata.annotations}
          note={target.annotationsNote}
        />
      </DialogContent>
    </Dialog>
  );
}

function EditMetadataDialog({
  target,
  mayAnnotate,
  onClose,
  onSaved,
}: {
  target: MetadataTarget;
  mayAnnotate: boolean;
  onClose: () => void;
  onSaved?: () => void;
}) {
  const client = useQueryClient();
  // What the dialog opened with, so that a refresh underneath it neither
  // changes what is being typed nor looks like the user's own edit.
  const [opened] = useState(target.metadata);
  const draft = useMetadataDraft(opened);

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      size="lg"
      title="Edit Labels and Annotations"
      description={target.name}
      submitLabel="Save Changes"
      successMessage={`Labels and annotations of "${target.name}" updated`}
      errorFallback="Failed to update labels and annotations"
      onSubmit={async () => {
        const changes = draft.changes();
        if (Object.keys(changes).length > 0) {
          await target.save(changes);
          await invalidateMetadata(client, [target]);
        }
        onSaved?.();
      }}
    >
      <MetadataFields
        draft={draft}
        node={target.node}
        place={target.place}
        labels={opened.labels ?? {}}
        labelsNote={target.labelsNote}
        annotations={opened.annotations}
        mayAnnotate={mayAnnotate}
        note={target.annotationsNote}
      />
    </FormDialog>
  );
}

/** The table button for a type without a page of its own. */
export function MetadataRowAction({
  target,
  onSaved,
}: {
  target: MetadataTarget;
  onSaved?: () => void;
}) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <RowAction
        icon={Tags}
        label={`Labels and annotations of ${target.name}`}
        title="Labels and annotations"
        onClick={() => setOpen(true)}
      />
      {open && <MetadataDialog target={target} onClose={() => setOpen(false)} onSaved={onSaved} />}
    </>
  );
}
