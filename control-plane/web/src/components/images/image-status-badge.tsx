"use client";

import {
  StatusBadge,
  type StatusBadgeConfig,
} from "@/components/ui/status-badge";
import type { ImageStatus } from "@/types/api";

interface ImageStatusBadgeProps {
  status: ImageStatus;
  downloadProgress?: number;
}

const statusConfig: Record<ImageStatus, StatusBadgeConfig> = {
  ready: {
    label: "Ready",
    className: "bg-success/20 text-success border-success/30 border",
  },
  uploading: {
    label: "Uploading",
    className: "bg-info/20 text-info border-info/30 border",
  },
  downloading: {
    label: "Downloading",
    className: "bg-info/20 text-info border-info/30 border",
  },
  validating: {
    label: "Validating",
    className: "bg-warning/20 text-warning border-warning/30 border",
  },
  pending: {
    label: "Pending",
    className:
      "bg-gray-500/20 text-muted-foreground border-gray-500/30 border",
  },
  error: {
    label: "Error",
    className: "bg-destructive/20 text-destructive border-destructive/30 border",
  },
};

export function ImageStatusBadge({
  status,
  downloadProgress,
}: ImageStatusBadgeProps) {
  const config =
    downloadProgress !== undefined
      ? {
          ...statusConfig,
          uploading: {
            ...statusConfig.uploading,
            label: `Uploading ${downloadProgress}%`,
          },
          downloading: {
            ...statusConfig.downloading,
            label: `Downloading ${downloadProgress}%`,
          },
        }
      : statusConfig;

  return <StatusBadge status={status} config={config} />;
}
