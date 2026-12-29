"use client";

import { useRef, useState } from "react";
import { KeyRound, Pencil, Plus, Tags, Trash2 } from "lucide-react";
import { changedFields } from "@/lib/changed-fields";
import { Field } from "@/components/ui/field";
import { WithInfo } from "@/components/ui/info-tip";
import { Input } from "@/components/ui/input";
import { FormDialog } from "@/components/ui/form-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Textarea } from "@/components/ui/textarea";
import { vmsApi } from "@/lib/api/vms";
import type { VM } from "@/types/api";

interface VMMetadataCardProps {
  vm: VM;
  onUpdated?: () => void;
}

interface EditableAnnotation {
  id: string;
  key: string;
  value: string;
}

function annotationsForEditor(annotations: Record<string, string>): EditableAnnotation[] {
  return Object.entries(annotations)
    .sort(([left], [right]) => left.localeCompare(right))
    .map(([key, value], index) => ({ id: `${index}:${key}`, key, value }));
}

function annotationsForRequest(entries: EditableAnnotation[]): Record<string, string> {
  const annotations: Record<string, string> = {};
  for (const [index, entry] of entries.entries()) {
    if (!entry.key) {
      throw new Error(`Annotation ${index + 1} needs a key`);
    }
    if (Object.hasOwn(annotations, entry.key)) {
      throw new Error(`Annotation key "${entry.key}" appears more than once`);
    }
    annotations[entry.key] = entry.value;
  }
  return annotations;
}

function keysForEditor(keys: string[]): string {
  return keys.join("\n");
}

function parseAuthorizedKeys(input: string): string[] {
  return input
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean);
}

export function VMMetadataCard({ vm, onUpdated }: VMMetadataCardProps) {
  const [open, setOpen] = useState(false);
  const annotationEntries = Object.entries(vm.annotations ?? {}).sort(([left], [right]) =>
    left.localeCompare(right)
  );
  const keyCount = vm.sshAuthorizedKeys?.length ?? 0;

  return (
    <>
      <Card className="bg-card border-border">
        <CardHeader className="flex flex-row items-center justify-between space-y-0">
          <div>
            <CardTitle className="text-lg font-semibold text-foreground">
              Instance metadata
            </CardTitle>
            <p className="mt-1 text-sm text-muted-foreground">
              Annotations and SSH keys published to this VM.
            </p>
          </div>
          <Button variant="outline" size="sm" onClick={() => setOpen(true)}>
            <Pencil className="h-4 w-4" />
            Edit Metadata
          </Button>
        </CardHeader>
        <CardContent className="space-y-4">
          <div>
            <div className="mb-2 flex items-center gap-2 text-sm font-medium text-foreground">
              <Tags className="h-4 w-4" />
              Annotations
            </div>
            {annotationEntries.length ? (
              <div className="flex flex-wrap gap-2">
                {annotationEntries.map(([key, value]) => (
                  <Badge key={key} variant="secondary" className="font-mono">
                    {key}={value}
                  </Badge>
                ))}
              </div>
            ) : (
              <p className="text-sm text-muted-foreground">No annotations</p>
            )}
          </div>
          <div>
            <div className="flex items-center gap-2 text-sm font-medium text-foreground">
              <KeyRound className="h-4 w-4" />
              Authorized keys
            </div>
            <p className="mt-1 text-sm text-muted-foreground">
              {keyCount === 1 ? "1 key published" : `${keyCount} keys published`}
            </p>
          </div>
        </CardContent>
      </Card>

      {open && (
        <VMMetadataDialog
          vm={vm}
          onOpenChange={setOpen}
          onUpdated={onUpdated}
        />
      )}
    </>
  );
}

function VMMetadataDialog({
  vm,
  onOpenChange,
  onUpdated,
}: {
  vm: VM;
  onOpenChange: (open: boolean) => void;
  onUpdated?: () => void;
}) {
  const usesIMDS = vm.metadataSource === "imds";
  const [annotations, setAnnotations] = useState(() => annotationsForEditor(vm.annotations ?? {}));
  const nextAnnotationID = useRef(annotations.length);
  const [authorizedKeys, setAuthorizedKeys] = useState(() =>
    keysForEditor(vm.sshAuthorizedKeys ?? [])
  );
  // What the editor opened with, so that saving sends only the user's changes
  // even when the VM is refreshed underneath it.
  const [initial] = useState(() => ({
    annotations: annotationsForRequest(annotations),
    sshAuthorizedKeys: parseAuthorizedKeys(authorizedKeys),
  }));

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      size="lg"
      title="Edit Instance Metadata"
      description="Empty fields clear the corresponding list."
      info={`Replaces the annotations and SSH keys published to ${vm.name}.`}
      submitLabel="Save Metadata"
      successMessage={`Instance metadata for "${vm.name}" updated`}
      errorFallback="Failed to update instance metadata"
      onSubmit={async () => {
        await vmsApi.patchMetadata(
          vm.id,
          changedFields(initial, {
            annotations: annotationsForRequest(annotations),
            sshAuthorizedKeys: parseAuthorizedKeys(authorizedKeys),
          })
        );
        onUpdated?.();
      }}
    >
      <div className="space-y-2">
        <div className="flex items-center justify-between">
          <WithInfo
            label="Annotations"
            info="Up to 64 key/value pairs. Values may span more than one line."
          >
            <span className="text-sm leading-none font-medium">Annotations</span>
          </WithInfo>
          <Button
            type="button"
            variant="outline"
            size="sm"
            disabled={annotations.length >= 64}
            onClick={() =>
              setAnnotations((current) => [
                ...current,
                { id: `new:${nextAnnotationID.current++}`, key: "", value: "" },
              ])
            }
          >
            <Plus className="h-4 w-4" />
            Add Annotation
          </Button>
        </div>
        {annotations.length ? (
          <div className="max-h-64 space-y-2 overflow-y-auto pr-1">
            {annotations.map((annotation, index) => (
              <div
                key={annotation.id}
                className="grid grid-cols-[minmax(0,1fr)_minmax(0,1.5fr)_auto] items-start gap-2"
              >
                <Input
                  value={annotation.key}
                  onChange={(event) =>
                    setAnnotations((current) =>
                      current.map((entry) =>
                        entry.id === annotation.id
                          ? { ...entry, key: event.target.value }
                          : entry
                      )
                    )
                  }
                  aria-label={`Annotation ${index + 1} key`}
                  placeholder="environment"
                  className="font-mono"
                />
                <Textarea
                  value={annotation.value}
                  onChange={(event) =>
                    setAnnotations((current) =>
                      current.map((entry) =>
                        entry.id === annotation.id
                          ? { ...entry, value: event.target.value }
                          : entry
                      )
                    )
                  }
                  aria-label={`Annotation ${index + 1} value`}
                  placeholder="production"
                  rows={1}
                  className="font-mono resize-y"
                />
                <Button
                  type="button"
                  variant="ghost"
                  size="icon"
                  aria-label={`Remove annotation ${index + 1}`}
                  onClick={() =>
                    setAnnotations((current) =>
                      current.filter((entry) => entry.id !== annotation.id)
                    )
                  }
                >
                  <Trash2 className="h-4 w-4" />
                </Button>
              </div>
            ))}
          </div>
        ) : (
          <p className="text-sm text-muted-foreground">No annotations</p>
        )}
      </div>

      <Field
        id="vmMetadataAuthorizedKeys"
        label="SSH authorized keys"
        hint="One OpenSSH public key per line."
      >
        <Textarea
          id="vmMetadataAuthorizedKeys"
          value={authorizedKeys}
          onChange={(event) => setAuthorizedKeys(event.target.value)}
          placeholder="ssh-ed25519 AAAA... operator@example"
          rows={7}
          className="font-mono text-xs resize-y"
        />
      </Field>

      <div className="rounded-md border border-warning/40 bg-warning/10 p-3 text-sm text-foreground">
        {usesIMDS ? (
          <>
            The VM&apos;s metadata changes without a restart, but cloud-init
            doesn&apos;t apply a new SSH key to a running guest. Reboot it, or
            run cloud-init clean and then cloud-init again. Changing keys live
            needs the VM guest agent.
          </>
        ) : (
          <>
            The VM&apos;s metadata changes, but cloud-init reads a seed ISO that
            can&apos;t change. A new SSH key has no effect, even after a reboot.
            Changing keys live needs the VM guest agent.
          </>
        )}
      </div>
    </FormDialog>
  );
}
