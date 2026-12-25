"use client";

import { useState } from "react";
import { useQuery } from "@tanstack/react-query";

import { CopyableCode } from "@/components/ui/copyable-code";
import { Field } from "@/components/ui/field";
import { FormDialogFrame } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { sandboxesApi } from "@/lib/api/sandboxes";

/** Shows a port inside a sandbox in the browser, or says how to forward it. */
export function OpenPortDialog({
  sandboxId,
  sandboxName,
  onClose,
}: {
  sandboxId: string;
  sandboxName: string;
  onClose: () => void;
}) {
  const [value, setValue] = useState("3000");
  const settings = useQuery({
    queryKey: ["sandbox-preview-settings"],
    queryFn: ({ signal }) => sandboxesApi.previewSettings(signal),
    staleTime: 5 * 60 * 1000,
  });
  const port = Number(value);
  const isValid = Number.isInteger(port) && port >= 1 && port <= 65535;
  // Ports below 1024 usually need root on the user's own machine.
  const mapping = port < 1024 ? `${port + 8000}:${port}` : `${port}`;

  return (
    <FormDialogFrame
      open
      onOpenChange={(open) => !open && onClose()}
      title="Open Port"
      description={`Reach a server that runs inside ${sandboxName}. Only people who may run commands in this sandbox can open it.`}
      submitLabel="Open in Browser"
      isPending={false}
      disabled={!isValid || !settings.data?.enabled}
      onSubmit={() => {
        // Opened directly from the click, or browsers would block the new tab.
        // That page asks for the preview's address and goes there.
        window.open(
          `/sandboxes/open?sandbox=${sandboxId}&port=${port}`,
          "_blank",
          "noopener"
        );
        onClose();
      }}
    >
      <Field
        id="open-port"
        label="Port"
        hint={
          settings.data?.sharedAddress
            ? "Your browser shows one preview at a time. Close the pages of the last one first, because they could reach this one."
            : "The port the server listens on inside the sandbox."
        }
      >
        <Input
          id="open-port"
          type="number"
          min={1}
          max={65535}
          value={value}
          onChange={(event) => setValue(event.target.value)}
          required
          autoFocus
        />
      </Field>
      {settings.data?.enabled === false && (
        <p className="text-sm text-muted-foreground">
          This Strato has no web address for previews. Use the command below, or
          ask an administrator to set <code>SANDBOX_PREVIEW_ORIGIN</code>.
        </p>
      )}
      {settings.isError && (
        <p role="alert" className="text-sm text-destructive">
          Couldn&apos;t find out whether previews are available. The command below
          works either way.
        </p>
      )}
      <CopyableCode
        label="Or forward it to your own machine"
        value={
          isValid
            ? `strato sandbox forward ${sandboxId} ${mapping}`
            : `strato sandbox forward ${sandboxId} PORT`
        }
        copyLabel="Copy command"
        toastMessage="Command copied"
        wrap
      />
    </FormDialogFrame>
  );
}
