"use client";

import { useRef, useState, type FormEvent } from "react";
import { FileUp, HardDrive, Upload, X } from "lucide-react";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
  DialogTrigger,
} from "@/components/ui/dialog";
import { DialogForm } from "@/components/ui/dialog-form";
import { DialogSubmitFooter } from "@/components/ui/dialog-submit-footer";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { useCreateImageFromURL, useUploadImage } from "@/lib/hooks/use-images";
import {
  CLOUD_IMAGE_DISTROS,
  catalogImageName,
  type CloudImageDistro,
  type CloudImageVersion,
} from "@/lib/cloud-images";
import { errorMessage } from "@/lib/errors";
import { formatMemory } from "@/lib/format-bytes";
import { cn } from "@/lib/utils";
import type { CPUArchitecture } from "@/types/api";
import {
  IMAGE_ARCHITECTURES as ARCHITECTURES,
  IMAGE_DISK_FORMATS as DISK_FORMATS,
  imageFormatFromURL as guessFormatFromURL,
  isValidImageChecksum as isValidChecksum,
  type ImageFormatChoice as FormatChoice,
} from "@/lib/image-upload-model";

/** A shared minimum height keeps the dialog still between tabs. */
const TAB_PANEL = "space-y-4 sm:min-h-72";

interface UploadImageDialogProps {
  projectId: string;
  onSuccess?: () => void;
}

export function UploadImageDialog({
  projectId,
  onSuccess,
}: UploadImageDialogProps) {
  const [open, setOpen] = useState(false);
  const [tab, setTab] = useState("upload");
  const [name, setName] = useState("");
  const [architecture, setArchitecture] = useState<CPUArchitecture>("x86_64");
  const [isSubmitting, setIsSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  // Upload-disk tab
  const [selectedFile, setSelectedFile] = useState<File | null>(null);
  const [format, setFormat] = useState<FormatChoice>("auto");
  const [dragging, setDragging] = useState(false);
  const [uploadProgress, setUploadProgress] = useState(0);

  // From-URL tab
  const [sourceURL, setSourceURL] = useState("");
  const [checksum, setChecksum] = useState("");

  // Popular-images tab
  const [selectedDistroId, setSelectedDistroId] = useState<string | null>(null);
  const [versionByDistro, setVersionByDistro] = useState<
    Record<string, string>
  >({});

  const fileInputRef = useRef<HTMLInputElement>(null);
  const createFromURL = useCreateImageFromURL(projectId);
  const uploadImage = useUploadImage(projectId);

  const resetForm = () => {
    setTab("upload");
    setName("");
    setArchitecture("x86_64");
    setSelectedFile(null);
    setFormat("auto");
    setDragging(false);
    setUploadProgress(0);
    setSourceURL("");
    setChecksum("");
    setSelectedDistroId(null);
    setVersionByDistro({});
    setError(null);
  };

  const handleOpenChange = (next: boolean) => {
    if (isSubmitting) return;
    if (!next) resetForm();
    setOpen(next);
  };

  const acceptFile = (file: File | undefined) => {
    if (!file) return;
    setSelectedFile(file);
    if (!name) {
      setName(file.name.replace(/\.[^.]+$/, ""));
    }
    // Prefill only when the extension actually names a format. Anything else
    // (`.img`, `.iso`, no extension) resets to auto rather than keeping the
    // previous file's value, which would otherwise be posted as a claim about
    // this one.
    const ext = file.name.split(".").pop()?.toLowerCase();
    const named = DISK_FORMATS.find((f) => f === ext);
    setFormat(named ?? "auto");
  };

  // --- Derived per-tab state -------------------------------------------------

  const trimmedURL = sourceURL.trim();
  const urlValid = /^https?:\/\/.+/i.test(trimmedURL);
  const guessedFormat = guessFormatFromURL(trimmedURL);
  const checksumValid = checksum.trim() === "" || isValidChecksum(checksum);

  const versionFor = (distro: CloudImageDistro): CloudImageVersion => {
    const label = versionByDistro[distro.id];
    return (
      distro.versions.find((v) => v.label === label) ?? distro.versions[0]
    );
  };

  const selectedDistro =
    CLOUD_IMAGE_DISTROS.find((d) => d.id === selectedDistroId) ?? null;
  const selectedVersion = selectedDistro ? versionFor(selectedDistro) : null;
  const selectedCatalogURL = selectedVersion?.urls[architecture];

  let disabled: boolean;
  let submitLabel: string;
  let hint: string;
  if (tab === "upload") {
    disabled = !selectedFile;
    submitLabel = "Upload Image";
    hint = !selectedFile
      ? "Select a disk image to continue"
      : format === "auto"
        ? `Format detected on upload · ${architecture}`
        : `${format} · ${architecture}`;
  } else if (tab === "url") {
    disabled = !urlValid || !name || !checksumValid;
    submitLabel = "Import Image";
    hint = !urlValid
      ? "Enter a valid image URL"
      : !checksumValid
        ? "Checksum must be 64 hex characters"
        : guessedFormat === "auto"
          ? `Format detected on download · ${architecture}`
          : `Detected ${guessedFormat} · ${architecture}`;
  } else {
    disabled = !selectedDistro || !selectedCatalogURL;
    submitLabel = "Download Image";
    hint =
      selectedDistro && selectedVersion
        ? selectedCatalogURL
          ? `${selectedDistro.name} ${selectedVersion.label} · ${selectedVersion.size}`
          : `${selectedDistro.name} ${selectedVersion.label} has no ${architecture} build`
        : "Choose an image to download";
  }

  // --- Submit ----------------------------------------------------------------

  const runSubmit = async (fn: () => Promise<unknown>) => {
    setIsSubmitting(true);
    setError(null);
    try {
      await fn();
      resetForm();
      setOpen(false);
      onSuccess?.();
    } catch (err) {
      setError(errorMessage(err, "Failed to add image"));
    } finally {
      setIsSubmitting(false);
    }
  };

  const handleSubmit = (event: FormEvent) => {
    event.preventDefault();
    if (disabled || isSubmitting) return;

    if (tab === "upload" && selectedFile) {
      setUploadProgress(0);
      void runSubmit(() =>
        uploadImage.mutateAsync({
          file: selectedFile,
          metadata: {
            name: name || selectedFile.name,
            architecture,
            // Omitted on auto so the server detects rather than being handed a
            // claim; it only overrides detection when told a format explicitly.
            format: format === "auto" ? undefined : format,
          },
          onProgress: setUploadProgress,
        }),
      );
      return;
    }

    if (tab === "url") {
      void runSubmit(() =>
        createFromURL.mutateAsync({
          name,
          architecture,
          sourceURL: trimmedURL,
          checksum: checksum.trim() ? checksum.trim().toLowerCase() : undefined,
        }),
      );
      return;
    }

    if (selectedDistro && selectedVersion && selectedCatalogURL) {
      void runSubmit(() =>
        createFromURL.mutateAsync({
          name: catalogImageName(selectedDistro, selectedVersion),
          description: `${selectedDistro.name} ${selectedVersion.label}`,
          architecture,
          sourceURL: selectedCatalogURL,
        }),
      );
    }
  };

  const architectureField = (id: string) => (
    <Field id={id} label="Architecture">
      <NativeSelect
        id={id}
        value={architecture}
        onChange={(e) => setArchitecture(e.target.value as CPUArchitecture)}
      >
        {ARCHITECTURES.map((arch) => (
          <option key={arch} value={arch}>
            {arch}
          </option>
        ))}
      </NativeSelect>
    </Field>
  );

  return (
    <Dialog open={open} onOpenChange={handleOpenChange}>
      <DialogTrigger asChild>
        <Button>
          <Upload className="h-4 w-4" />
          Add Image
        </Button>
      </DialogTrigger>

      <DialogContent size="xl">
        <DialogHeader>
          <DialogTitle>Add Image</DialogTitle>
          <DialogDescription>
            Bring a disk image into your organization&apos;s image library.
          </DialogDescription>
        </DialogHeader>

        <DialogForm
          onSubmit={handleSubmit}
          disabled={isSubmitting}
          footer={
            <DialogSubmitFooter
              submitLabel={submitLabel}
              pendingLabel={tab === "upload" ? "Uploading…" : "Starting…"}
              isPending={isSubmitting}
              disabled={disabled}
              onCancel={() => handleOpenChange(false)}
              leading={
                <p className="self-center text-xs text-muted-foreground">
                  {hint}
                </p>
              }
            />
          }
        >
          <Tabs value={tab} onValueChange={setTab} className="gap-4">
            <TabsList>
              <TabsTrigger value="upload">Upload Disk</TabsTrigger>
              <TabsTrigger value="url">From URL</TabsTrigger>
              <TabsTrigger value="popular">Popular Images</TabsTrigger>
            </TabsList>

            <TabsContent value="upload" className={TAB_PANEL}>
              <input
                ref={fileInputRef}
                type="file"
                aria-label="Disk image file"
                accept=".qcow2,.img,.raw,.iso,.vmdk,.vhd,.vhdx"
                onChange={(e) => {
                  acceptFile(e.target.files?.[0]);
                  // So that choosing the same file after removing it still counts.
                  e.target.value = "";
                }}
                className="hidden"
              />

              {!selectedFile ? (
                <button
                  type="button"
                  onClick={() => fileInputRef.current?.click()}
                  onDragOver={(e) => {
                    e.preventDefault();
                    setDragging(true);
                  }}
                  onDragLeave={(e) => {
                    e.preventDefault();
                    setDragging(false);
                  }}
                  onDrop={(e) => {
                    e.preventDefault();
                    setDragging(false);
                    acceptFile(e.dataTransfer.files?.[0]);
                  }}
                  className={cn(
                    "flex w-full flex-col items-center gap-2 rounded-md border border-dashed px-5 py-8 text-center text-sm transition-colors outline-none focus-visible:border-ring focus-visible:ring-[3px] focus-visible:ring-ring/50",
                    dragging
                      ? "border-info bg-info/10"
                      : "border-input bg-muted/40 hover:border-ring"
                  )}
                >
                  <FileUp
                    className="size-6 text-muted-foreground"
                    aria-hidden="true"
                  />
                  <span className="font-medium text-foreground">
                    Drop a disk image here, or{" "}
                    <span className="text-info">browse</span>
                  </span>
                  <span className="text-xs text-muted-foreground">
                    qcow2 · raw · vmdk · vhd · vhdx
                  </span>
                </button>
              ) : (
                <div className="flex items-center gap-3 rounded-md border border-border bg-muted/40 px-4 py-3">
                  <HardDrive
                    className="size-5 shrink-0 text-muted-foreground"
                    aria-hidden="true"
                  />
                  <div className="min-w-0 flex-1">
                    <div className="truncate font-mono text-sm font-medium">
                      {selectedFile.name}
                    </div>
                    <div className="text-xs text-muted-foreground">
                      {formatMemory(selectedFile.size)} · ready to upload
                    </div>
                  </div>
                  <Button
                    type="button"
                    variant="ghost"
                    size="sm"
                    aria-label="Remove file"
                    title="Remove file"
                    onClick={() => setSelectedFile(null)}
                  >
                    <X />
                  </Button>
                </div>
              )}

              <div className="grid gap-4 sm:grid-cols-3">
                <Field id="upload-name" label="Image Name">
                  <Input
                    id="upload-name"
                    value={name}
                    onChange={(e) => setName(e.target.value)}
                    placeholder="my-custom-image"
                  />
                </Field>
                <Field id="upload-format" label="Disk Format">
                  <NativeSelect
                    id="upload-format"
                    value={format}
                    onChange={(e) => setFormat(e.target.value as FormatChoice)}
                  >
                    <option value="auto">Detect automatically</option>
                    {DISK_FORMATS.map((f) => (
                      <option key={f} value={f}>
                        {f}
                      </option>
                    ))}
                  </NativeSelect>
                </Field>
                {architectureField("upload-arch")}
              </div>

              {isSubmitting && uploadProgress > 0 && uploadProgress < 100 && (
                <div className="space-y-1">
                  <div className="flex justify-between text-xs text-muted-foreground">
                    <span>Uploading…</span>
                    <span>{uploadProgress}%</span>
                  </div>
                  <div
                    role="progressbar"
                    aria-label="Upload progress"
                    aria-valuemin={0}
                    aria-valuemax={100}
                    aria-valuenow={uploadProgress}
                    className="h-2 overflow-hidden rounded-full bg-muted"
                  >
                    <div
                      className="h-full bg-info transition-all duration-300"
                      style={{ width: `${uploadProgress}%` }}
                    />
                  </div>
                </div>
              )}
            </TabsContent>

            <TabsContent value="url" className={TAB_PANEL}>
              <Field
                id="source-url"
                label="Image URL"
                hint="Strato streams the image directly from the source. HTTP(S) endpoints are supported."
              >
                <Input
                  id="source-url"
                  type="url"
                  value={sourceURL}
                  onChange={(e) => setSourceURL(e.target.value)}
                  placeholder="https://cloud-images.example.com/disk.qcow2"
                  aria-invalid={trimmedURL !== "" && !urlValid}
                  className="font-mono"
                />
              </Field>
              <div className="grid gap-4 sm:grid-cols-2">
                <Field id="url-name" label="Image Name">
                  <Input
                    id="url-name"
                    value={name}
                    onChange={(e) => setName(e.target.value)}
                    placeholder="ubuntu-24-04-base"
                  />
                </Field>
                {architectureField("url-arch")}
              </div>
              <Field
                id="url-checksum"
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
                  id="url-checksum"
                  value={checksum}
                  onChange={(e) => setChecksum(e.target.value)}
                  spellCheck={false}
                  aria-invalid={!checksumValid}
                  className="font-mono"
                />
              </Field>
            </TabsContent>

            <TabsContent value="popular" className={TAB_PANEL}>
              <div className="grid gap-4 sm:grid-cols-2">
                {architectureField("popular-arch")}
              </div>
              <div
                role="radiogroup"
                aria-label="Image"
                className="grid gap-2 sm:grid-cols-2"
              >
                {CLOUD_IMAGE_DISTROS.map((distro) => {
                  const version = versionFor(distro);
                  const on = selectedDistroId === distro.id;
                  const available = Boolean(version.urls[architecture]);
                  return (
                    <div
                      key={distro.id}
                      className={cn(
                        "flex items-center gap-3 rounded-md border px-3 py-2.5 transition-colors",
                        on
                          ? "border-primary bg-accent"
                          : "border-border hover:border-ring",
                        !available && "opacity-55"
                      )}
                    >
                      <label className="flex min-w-0 flex-1 cursor-pointer items-center gap-3">
                        <input
                          type="radio"
                          name="popular-image"
                          value={distro.id}
                          checked={on}
                          onChange={() => setSelectedDistroId(distro.id)}
                          className="size-4 shrink-0 accent-primary"
                        />
                        <span
                          className="flex size-9 shrink-0 items-center justify-center rounded-md font-mono text-base font-bold text-white"
                          style={{ background: distro.color }}
                          aria-hidden="true"
                        >
                          {distro.logo}
                        </span>
                        <span className="min-w-0 flex-1 text-sm">
                          <span className="font-medium">{distro.name}</span>{" "}
                          <span className="text-xs text-muted-foreground">
                            {available ? version.size : `no ${architecture}`}
                          </span>
                          <span className="block text-xs text-muted-foreground">
                            {distro.description}
                          </span>
                        </span>
                      </label>
                      <NativeSelect
                        aria-label={`${distro.name} version`}
                        value={version.label}
                        onChange={(e) =>
                          setVersionByDistro((prev) => ({
                            ...prev,
                            [distro.id]: e.target.value,
                          }))
                        }
                        className="w-28 shrink-0"
                      >
                        {distro.versions.map((v) => (
                          <option key={v.label} value={v.label}>
                            {v.label}
                          </option>
                        ))}
                      </NativeSelect>
                    </div>
                  );
                })}
              </div>
            </TabsContent>
          </Tabs>

          {error && (
            <p role="alert" className="text-sm text-destructive">
              {error}
            </p>
          )}
        </DialogForm>
      </DialogContent>
    </Dialog>
  );
}
