"use client";

import { Pencil, Trash2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Badge } from "@/components/ui/badge";
import { ResourceReport } from "./resource-reports";
import { UsageBar } from "./usage-bar";
import type { HierarchyQuota } from "@/types/api";

interface QuotaCardProps {
  quota: HierarchyQuota;
  canManage: boolean;
  onEdit: (quota: HierarchyQuota) => void;
  onDelete: (quota: HierarchyQuota) => void;
}

export function QuotaCard({
  quota,
  canManage,
  onEdit,
  onDelete,
}: QuotaCardProps) {
  const { limits, usage, utilization } = quota;
  // The API can omit an unlimited optional limit or encode it as null.
  const maxVolumes = limits.maxVolumes ?? null;
  const maxObjectStorage = limits.maxObjectStorageGB ?? null;
  const reservedObjectStorage = usage.reservedObjectStorageGB ?? 0;

  return (
    <div className="rounded-lg border border-border bg-muted/50 p-4 space-y-3">
      <div className="flex items-start justify-between gap-2">
        <div className="min-w-0">
          <div className="flex items-center gap-2">
            <span className="font-medium text-foreground truncate">
              {quota.name}
            </span>
            {!quota.isEnabled && (
              <Badge
                variant="outline"
                className="border-input text-muted-foreground"
              >
                Disabled
              </Badge>
            )}
            {quota.environment && (
              <Badge
                variant="outline"
                className="border-info/40 text-info"
              >
                {quota.environment}
              </Badge>
            )}
          </div>
        </div>
        {canManage && (
          <div className="flex shrink-0 gap-1">
            <Button
              variant="ghost"
              size="icon"
              className="h-7 w-7 text-muted-foreground hover:text-foreground hover:bg-accent"
              onClick={() => onEdit(quota)}
              aria-label="Edit quota"
            >
              <Pencil className="h-3.5 w-3.5" />
            </Button>
            <Button
              variant="ghost"
              size="icon"
              className="h-7 w-7 text-muted-foreground hover:text-destructive hover:bg-accent"
              onClick={() => onDelete(quota)}
              aria-label="Delete quota"
            >
              <Trash2 className="h-3.5 w-3.5" />
            </Button>
          </div>
        )}
      </div>

      <div className="grid gap-3 sm:grid-cols-2">
        <UsageBar
          label="vCPUs"
          used={usage.reservedVCPUs}
          limit={limits.maxVCPUs}
          percent={utilization.cpuPercent}
        />
        <UsageBar
          label="Memory"
          used={usage.reservedMemoryGB}
          limit={limits.maxMemoryGB}
          unit="GiB"
          decimals={1}
          percent={utilization.memoryPercent}
        />
        {/* Provisioned bytes, not what thin Ceph images actually consume:
            a site's real cluster usage is shown with its Ceph cluster. */}
        <UsageBar
          label="Storage (provisioned)"
          used={usage.reservedStorageGB}
          limit={limits.maxStorageGB}
          unit="GiB"
          decimals={1}
          percent={utilization.storagePercent}
        />
        <UsageBar
          label="VMs"
          used={usage.vmCount}
          limit={limits.maxVMs}
          percent={utilization.vmPercent}
        />
        <UsageBar
          label="Sandboxes"
          used={usage.sandboxCount}
          limit={limits.maxSandboxes}
          percent={utilization.sandboxPercent}
        />
        {maxVolumes !== null && (
          <UsageBar
            label="Volumes"
            used={usage.volumeCount ?? 0}
            limit={maxVolumes}
            percent={utilization.volumePercent ?? 0}
          />
        )}
        {maxObjectStorage !== null && (
          <UsageBar
            label="Object storage (reserved)"
            used={reservedObjectStorage}
            limit={maxObjectStorage}
            unit="GiB"
            decimals={1}
            percent={(reservedObjectStorage / maxObjectStorage) * 100}
          />
        )}
      </div>

      {quota.id && <ResourceReport kind="quota" name={quota.name} id={quota.id} />}
      {(!quota.environment || maxVolumes === null) && (
        <div className="text-xs text-muted-foreground">
          {!quota.environment && (
            <>Networks: {usage.networkCount} / {limits.maxNetworks}</>
          )}
          {!quota.environment && maxVolumes === null && <> &middot; </>}
          {maxVolumes === null && <>Volumes: {usage.volumeCount ?? 0} (no limit)</>}
        </div>
      )}
    </div>
  );
}
