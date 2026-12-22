import {
  StatusBadge,
  type StatusBadgeConfig,
} from "@/components/ui/status-badge";
import type { VolumeStatus } from "@/types/api";

const statusConfig: Record<VolumeStatus, StatusBadgeConfig> = {
  creating: {
    label: "Creating",
    className: "bg-info/20 text-info border-info/30 animate-pulse",
  },
  available: {
    label: "Available",
    className: "bg-success/20 text-success border-success/30",
  },
  attaching: {
    label: "Attaching",
    className:
      "bg-warning/20 text-warning border-warning/30 animate-pulse",
  },
  attached: {
    label: "Attached",
    className: "bg-info/20 text-info border-info/30",
  },
  detaching: {
    label: "Detaching",
    className:
      "bg-warning/20 text-warning border-warning/30 animate-pulse",
  },
  resizing: {
    label: "Resizing",
    className:
      "bg-warning/20 text-warning border-warning/30 animate-pulse",
  },
  snapshotting: {
    label: "Snapshotting",
    className:
      "bg-purple-500/20 text-purple-600 dark:text-purple-400 border-purple-500/30 animate-pulse",
  },
  cloning: {
    label: "Cloning",
    className:
      "bg-purple-500/20 text-purple-600 dark:text-purple-400 border-purple-500/30 animate-pulse",
  },
  deleting: {
    label: "Deleting",
    className: "bg-destructive/20 text-destructive border-destructive/30 animate-pulse",
  },
  error: {
    label: "Error",
    className: "bg-destructive/20 text-destructive border-destructive/30",
  },
};

const pendingClassName =
  "bg-warning/20 text-warning border-warning/30 animate-pulse";

export function VolumeStatusBadge({
  status,
  volumeId,
}: {
  status: VolumeStatus;
  /** When provided, an in-flight mutation on this volume overrides the label. */
  volumeId?: string;
}) {
  return (
    <StatusBadge
      status={status}
      config={statusConfig}
      resourceId={volumeId}
      pendingClassName={pendingClassName}
    />
  );
}
