import type { AgentStatus, VMStatus } from "@/types/api";

// Series colors for the capacity charts, which are the same in both themes.
export const CHART_CPU = "#3c87dd";
export const CHART_MEMORY = "#a06fd4";

// Status colors, for inline styles. Elsewhere use the utility classes.
export const STATUS_GREEN = "var(--success)";
export const STATUS_AMBER = "var(--warning)";
export const STATUS_RED = "var(--destructive)";
export const STATUS_GRAY = "var(--neutral)";

export const agentStatusColors: Record<AgentStatus, string> = {
  online: STATUS_GREEN,
  connecting: STATUS_AMBER,
  error: STATUS_RED,
  offline: STATUS_GRAY,
};

export const vmStatusDots: Record<VMStatus, string> = {
  Running: STATUS_GREEN,
  Starting: "var(--info)",
  Stopping: STATUS_AMBER,
  Paused: STATUS_AMBER,
  Shutdown: STATUS_GRAY,
  Created: STATUS_GRAY,
  Unknown: STATUS_GRAY,
  Error: STATUS_RED,
};

/** Compact age like "12d", "3h", "45m" from an ISO timestamp. */
export function formatAge(iso: string): string {
  const ms = Date.now() - new Date(iso).getTime();
  if (Number.isNaN(ms) || ms < 0) return "—";
  const minutes = Math.floor(ms / 60_000);
  if (minutes < 60) return `${minutes}m`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `${hours}h`;
  return `${Math.floor(hours / 24)}d`;
}

export function createdWithinLastDay(iso: string): boolean {
  const age = Date.now() - new Date(iso).getTime();
  return age >= 0 && age < 24 * 60 * 60 * 1000;
}

export function reservedPercent(total: number, available: number): number {
  if (total <= 0) return 0;
  const used = Math.max(0, total - available);
  return Math.min(100, Math.round((used / total) * 100));
}
