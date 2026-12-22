import {
  StatusBadge,
  type StatusBadgeConfig,
} from "@/components/ui/status-badge";
import type { AgentStatus } from "@/types/api";

const statusConfig: Record<AgentStatus, StatusBadgeConfig> = {
  online: {
    label: "Online",
    className: "bg-success/20 text-success border-success/30",
  },
  offline: {
    label: "Offline",
    className: "bg-destructive/20 text-destructive border-destructive/30",
  },
  connecting: {
    label: "Connecting",
    className: "bg-warning/20 text-warning border-warning/30",
  },
  error: {
    label: "Error",
    className: "bg-destructive/20 text-destructive border-destructive/30",
  },
};

export function AgentStatusBadge({ status }: { status: AgentStatus }) {
  return <StatusBadge status={status} config={statusConfig} />;
}
