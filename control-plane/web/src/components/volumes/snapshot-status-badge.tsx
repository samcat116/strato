import {
  StatusBadge,
  type StatusBadgeConfig,
} from "@/components/ui/status-badge";
import type { SnapshotStatus } from "@/types/api";

const statusConfig: Record<SnapshotStatus, StatusBadgeConfig> = {
  creating: {
    label: "Creating",
    className: "bg-info/20 text-info border-info/30 animate-pulse",
  },
  available: {
    label: "Available",
    className: "bg-success/20 text-success border-success/30",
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

// No resourceId is passed, so this badge has no pending-mutation override —
// the snapshot table communicates in-flight deletes through `status` alone.
export function SnapshotStatusBadge({ status }: { status: SnapshotStatus }) {
  return <StatusBadge status={status} config={statusConfig} />;
}
