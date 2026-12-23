"use client";

import Link from "next/link";
import { Loader2 } from "lucide-react";
import { Label } from "@/components/ui/label";
import { NativeSelect } from "@/components/ui/native-select";
import type { Image } from "@/types/api";

interface VMImageSelectorProps {
  projectId?: string;
  imagesLoading: boolean;
  readyImages: Image[];
  imageId: string;
  isLoading: boolean;
  onSelect: (imageId: string) => void;
}

export function VMImageSelector({
  projectId,
  imagesLoading,
  readyImages,
  imageId,
  isLoading,
  onSelect,
}: VMImageSelectorProps) {
  return (
    <div className="space-y-2">
      <Label htmlFor="image" className="text-foreground">
        Disk Image
      </Label>
      {!projectId ? (
        <div className="text-sm text-muted-foreground py-2">
          No project available. Create a project first to upload images.
        </div>
      ) : imagesLoading ? (
        <div className="flex items-center gap-2 text-muted-foreground text-sm">
          <Loader2 className="h-4 w-4 animate-spin" />
          Loading images...
        </div>
      ) : readyImages.length === 0 ? (
        <div className="text-sm text-muted-foreground py-2">
          No images available.{" "}
          <Link href="/images" className="text-info hover:underline">
            Upload an image
          </Link>{" "}
          first.
        </div>
      ) : (
        <NativeSelect
          id="image"
          value={imageId}
          onChange={(event) => onSelect(event.target.value)}
          disabled={isLoading}
        >
          <option value="" disabled>
            Select an image
          </option>
          {readyImages.map((image) => (
            <option key={image.id} value={image.id!}>
              {image.name}
              {image.sizeFormatted ? ` (${image.sizeFormatted})` : ""}
            </option>
          ))}
        </NativeSelect>
      )}
    </div>
  );
}
