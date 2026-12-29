import { StatusBadge, type StatusBadgeConfig } from "@/components/ui/status-badge";
import type { ObjectStorageGateway, ObjectStorageSpace } from "@/lib/api/object-storage";

const working = "bg-info/20 text-info border-info/30 animate-pulse";
const good = "bg-success/20 text-success border-success/30";
const bad = "bg-destructive/20 text-destructive border-destructive/30";

const stateConfig: Record<ObjectStorageSpace["status"], StatusBadgeConfig> = {
  ready: { label: "Ready", className: good },
  pending: { label: "Pending", className: working },
  error: { label: "Error", className: bad },
  deleting: { label: "Deleting", className: working },
};

const healthConfig: Record<ObjectStorageGateway["health"], StatusBadgeConfig> = {
  ok: { label: "Working", className: good },
  error: { label: "Error", className: bad },
  unknown: { label: "Not checked", className: "bg-neutral/20 text-neutral border-neutral/30" },
};

/** Whether the gateway has something as it is wanted, and what is in the way. */
export function ObjectStorageStatus({
  item,
  notes = [],
}: {
  item: { status: ObjectStorageSpace["status"]; lastError?: string | null };
  /** More that went wrong. */
  notes?: (string | null | undefined)[];
}) {
  return (
    <>
      <StatusBadge status={item.status} config={stateConfig} />
      {[item.lastError, ...notes].map(
        (note, index) =>
          note && (
            <p key={index} className="mt-1 max-w-72 whitespace-normal text-xs text-destructive">
              {note}
            </p>
          )
      )}
    </>
  );
}

export function GatewayHealthBadge({ health }: { health: ObjectStorageGateway["health"] }) {
  return <StatusBadge status={health} config={healthConfig} />;
}
