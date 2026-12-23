"use client";

import { useState } from "react";

import { UploadProgress } from "@/components/images/upload-progress";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { useAddArtifact } from "@/lib/hooks/use-images";
import { isValidImageChecksum } from "@/lib/image-upload-model";
import type { ArtifactKind, Image } from "@/types/api";

/** In the order a Firecracker image needs them, then QEMU's one. */
const ARTIFACT_KINDS: { kind: ArtifactKind; label: string; hint: string }[] = [
  { kind: "kernel", label: "Kernel", hint: "An uncompressed Linux kernel. Firecracker needs one." },
  { kind: "rootfs", label: "Root filesystem", hint: "The disk a Firecracker VM boots from. It needs one." },
  { kind: "initramfs", label: "Initramfs", hint: "Loaded with the kernel. Optional for Firecracker." },
  { kind: "disk-image", label: "Disk image", hint: "The disk a QEMU VM boots from." },
];

interface AddArtifactDialogProps {
  image: Image;
  projectId: string;
  open: boolean;
  onOpenChange: (open: boolean) => void;
}

/** Adds one boot file to an image, uploaded or fetched from a URL. */
export function AddArtifactDialog({
  image,
  projectId,
  open,
  onOpenChange,
}: AddArtifactDialogProps) {
  const added = new Map(
    image.artifacts.map((artifact) => [artifact.kind, artifact])
  );
  const [kind, setKind] = useState<ArtifactKind>(
    () => ARTIFACT_KINDS.find((option) => !added.has(option.kind))?.kind ?? "kernel"
  );
  const [source, setSource] = useState("file");
  const [file, setFile] = useState<File | null>(null);
  const [progress, setProgress] = useState(0);
  const [sourceURL, setSourceURL] = useState("");
  const [checksum, setChecksum] = useState("");
  const addArtifact = useAddArtifact(projectId, image.id!);

  const selected = ARTIFACT_KINDS.find((option) => option.kind === kind)!;
  const replaced = added.get(kind);
  const url = sourceURL.trim();
  const urlValid = /^https?:\/\/.+/i.test(url);
  const expected = checksum.trim().toLowerCase();
  const checksumValid = expected === "" || isValidImageChecksum(expected);
  const fromFile = source === "file";

  const add = () => {
    if (!fromFile) {
      return addArtifact.mutateAsync({
        kind,
        sourceURL: url,
        checksum: expected || undefined,
      });
    }
    if (!file) throw new Error("Choose a file");
    setProgress(0);
    return addArtifact.mutateAsync({ kind, file, onProgress: setProgress });
  };

  return (
    <FormDialog
      open={open}
      onOpenChange={onOpenChange}
      title="Add Artifact"
      description={`Add a file that VMs boot from to ${image.name} (${image.architecture}).`}
      submitLabel={replaced ? "Replace Artifact" : "Add Artifact"}
      pendingLabel={fromFile ? "Uploading…" : "Starting…"}
      disabled={fromFile ? !file : !urlValid || !checksumValid}
      onSubmit={async () => add()}
      successMessage={
        fromFile
          ? `${selected.label} added`
          : `Downloading the ${selected.label.toLowerCase()}`
      }
      errorFallback="Failed to add the artifact"
    >
      <Field
        id="artifact-kind"
        label="Kind"
        hint={
          replaced ? (
            <span className="text-warning">
              This replaces {replaced.filename}, which the image has now.
            </span>
          ) : (
            selected.hint
          )
        }
      >
        <NativeSelect
          id="artifact-kind"
          value={kind}
          onChange={(event) => setKind(event.target.value as ArtifactKind)}
        >
          {ARTIFACT_KINDS.map((option) => (
            <option key={option.kind} value={option.kind}>
              {option.label}
            </option>
          ))}
        </NativeSelect>
      </Field>

      <Tabs value={source} onValueChange={setSource} className="gap-4">
        <TabsList>
          <TabsTrigger value="file">Upload File</TabsTrigger>
          <TabsTrigger value="url">From URL</TabsTrigger>
        </TabsList>
        {/* A shared minimum height keeps the dialog still between tabs. */}
        <TabsContent value="file" className="space-y-4 sm:min-h-44">
          <Field id="artifact-file" label="File" hint="Up to 4 GiB.">
            <Input
              id="artifact-file"
              type="file"
              onChange={(event) => setFile(event.target.files?.[0] ?? null)}
            />
          </Field>
          {addArtifact.isPending && <UploadProgress percent={progress} />}
        </TabsContent>
        <TabsContent value="url" className="space-y-4 sm:min-h-44">
          <Field
            id="artifact-url"
            label="URL"
            hint="The control plane downloads it in the background."
          >
            <Input
              id="artifact-url"
              type="url"
              value={sourceURL}
              onChange={(event) => setSourceURL(event.target.value)}
              placeholder="https://images.example.com/vmlinux"
              aria-invalid={url !== "" && !urlValid}
              className="font-mono"
            />
          </Field>
          <Field
            id="artifact-checksum"
            label="SHA-256 Checksum (optional)"
            hint={
              checksumValid ? (
                "Checked after the download."
              ) : (
                <span className="text-destructive">
                  Must be 64 hexadecimal characters.
                </span>
              )
            }
          >
            <Input
              id="artifact-checksum"
              value={checksum}
              onChange={(event) => setChecksum(event.target.value)}
              spellCheck={false}
              aria-invalid={!checksumValid}
              className="font-mono"
            />
          </Field>
        </TabsContent>
      </Tabs>
    </FormDialog>
  );
}
