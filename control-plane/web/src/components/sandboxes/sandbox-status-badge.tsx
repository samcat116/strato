"use client";

import {
  StatusBadge,
  type StatusBadgeConfig,
} from "@/components/ui/status-badge";
import type { SandboxStatus } from "@/types/api";

const statusConfig: Record<SandboxStatus, StatusBadgeConfig> = {
  Running: {
    label: "Running",
    className: "bg-success/20 text-success border-success/30",
  },
  Stopped: {
    label: "Stopped",
    className: "bg-gray-500/20 text-muted-foreground border-gray-500/30",
  },
  Suspended: {
    label: "Suspended",
    className: "bg-gray-500/20 text-muted-foreground border-gray-500/30",
  },
  Exited: {
    label: "Exited",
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

export function SandboxStatusBadge({
  status,
  sandboxId,
  exitCode,
}: {
  status: SandboxStatus;
  /** When provided, an in-flight mutation on this sandbox overrides the status label. */
  sandboxId?: string;
  /** Shown alongside the "Exited" label; a non-zero code is styled as a failure. */
  exitCode?: number | null;
}) {
  // A workload that exited non-zero reads as a failure; exit 0 stays neutral.
  // Folded into the config map (rather than short-circuiting the render) so an
  // in-flight mutation still takes priority over the exit label.
  const failed = exitCode != null && exitCode !== 0;
  const config =
    status === "Exited"
      ? {
          ...statusConfig,
          Exited: {
            label: exitCode != null ? `Exited (${exitCode})` : "Exited",
            className: failed
              ? "bg-destructive/20 text-destructive border-destructive/30"
              : statusConfig.Exited.className,
          },
        }
      : statusConfig;

  return (
    <StatusBadge status={status} config={config} resourceId={sandboxId} />
  );
}
