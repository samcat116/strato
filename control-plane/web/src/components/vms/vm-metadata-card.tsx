"use client";

import { useState } from "react";
import { KeyRound, Pencil } from "lucide-react";
import { changedFields } from "@/lib/changed-fields";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Textarea } from "@/components/ui/textarea";
import { vmsApi } from "@/lib/api/vms";
import type { VM } from "@/types/api";

interface VMMetadataCardProps {
  vm: VM;
  onUpdated?: () => void;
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
              SSH keys published to this VM.
            </p>
          </div>
          <Button variant="outline" size="sm" onClick={() => setOpen(true)}>
            <Pencil className="h-4 w-4" />
            Edit SSH Keys
          </Button>
        </CardHeader>
        <CardContent className="space-y-4">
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
  const [authorizedKeys, setAuthorizedKeys] = useState(() =>
    keysForEditor(vm.sshAuthorizedKeys ?? [])
  );
  // What the editor opened with, so that saving sends only the user's changes
  // even when the VM is refreshed underneath it.
  const [initial] = useState(() => ({
    sshAuthorizedKeys: parseAuthorizedKeys(authorizedKeys),
  }));

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      size="lg"
      title="Edit SSH Keys"
      info={`Replaces the SSH keys published to ${vm.name}. Leave it empty to publish none.`}
      submitLabel="Save Changes"
      successMessage={`SSH keys of "${vm.name}" updated`}
      errorFallback="Failed to update SSH keys"
      onSubmit={async () => {
        await vmsApi.patchMetadata(
          vm.id,
          changedFields(initial, {
                    sshAuthorizedKeys: parseAuthorizedKeys(authorizedKeys),
          })
        );
        onUpdated?.();
      }}
    >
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
