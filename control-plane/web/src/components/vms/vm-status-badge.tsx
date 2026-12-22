"use client";

import {
  StatusBadge,
  type StatusBadgeConfig,
} from "@/components/ui/status-badge";
import type { VMStatus } from "@/types/api";

const statusConfig: Record<VMStatus, StatusBadgeConfig> = {
  Running: {
    label: "Running",
    className: "bg-success/20 text-success border-success/30",
  },
  Shutdown: {
    label: "Stopped",
    className: "bg-gray-500/20 text-muted-foreground border-gray-500/30",
  },
  Paused: {
    label: "Paused",
    className: "bg-warning/20 text-warning border-warning/30",
  },
  Created: {
    label: "Created",
    className: "bg-info/20 text-info border-info/30",
  },
  Starting: {
    label: "Starting",
    className:
      "bg-success/20 text-success border-success/30 animate-pulse",
  },
  Stopping: {
    label: "Stopping",
    className: "bg-gray-500/20 text-muted-foreground border-gray-500/30 animate-pulse",
  },
  Error: {
    label: "Error",
    className: "bg-destructive/20 text-destructive border-destructive/30",
  },
  Unknown: {
    label: "Unknown",
    className: "bg-gray-500/20 text-muted-foreground border-gray-500/30",
  },
};

export function VMStatusBadge({
  status,
  vmId,
}: {
  status: VMStatus;
  /** When provided, an in-flight mutation on this VM overrides the status label. */
  vmId?: string;
}) {
  return <StatusBadge status={status} config={statusConfig} resourceId={vmId} />;
}
