import {
  StatusBadge,
  type StatusBadgeConfig,
} from "@/components/ui/status-badge";
import type { LoadBalancer } from "@/lib/api/platform-services";

const stateConfig: Record<LoadBalancer["observedState"], StatusBadgeConfig> = {
  active: {
    label: "Active",
    className: "bg-success/20 text-success border-success/30",
  },
  pending: {
    label: "Pending",
    className: "bg-info/20 text-info border-info/30 animate-pulse",
  },
  error: {
    label: "Error",
    className: "bg-destructive/20 text-destructive border-destructive/30",
  },
};

type HealthStatus = LoadBalancer["backends"][number]["healthStatus"];

const healthConfig: Record<HealthStatus, StatusBadgeConfig> = {
  online: {
    label: "Healthy",
    className: "bg-success/20 text-success border-success/30",
  },
  offline: {
    label: "Unhealthy",
    className: "bg-destructive/20 text-destructive border-destructive/30",
  },
  error: {
    label: "Check error",
    className: "bg-destructive/20 text-destructive border-destructive/30",
  },
  unknown: {
    label: "Not checked",
    className: "bg-gray-500/20 text-muted-foreground border-gray-500/30",
  },
};

export function LoadBalancerStatusBadge({
  state,
}: {
  state: LoadBalancer["observedState"];
}) {
  return <StatusBadge status={state} config={stateConfig} />;
}

export function BackendHealthBadge({ status }: { status: HealthStatus }) {
  return <StatusBadge status={status} config={healthConfig} />;
}
