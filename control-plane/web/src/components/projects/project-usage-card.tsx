"use client";

import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { Skeleton } from "@/components/ui/skeleton";
import { useProjectStats } from "@/lib/hooks/use-projects";

const amount = new Intl.NumberFormat(undefined, { maximumFractionDigits: 1 });

/** A project's VMs, by environment, and the resources they were given. */
export function ProjectUsageCard({ projectId }: { projectId: string }) {
  const { data: stats, isLoading, error, refetch } = useProjectStats(projectId);

  return (
    <Card>
      <CardHeader>
        <CardTitle>Usage</CardTitle>
        <CardDescription>
          What this project&apos;s VMs are sized for. Sandboxes and additional
          volumes aren&apos;t counted.
        </CardDescription>
      </CardHeader>
      <CardContent className="space-y-6">
        <QueryErrorNotice
          resource="usage"
          error={error}
          hasData={stats !== undefined}
          onRetry={() => void refetch()}
        />
        {isLoading && (
          <Skeleton className="h-24 w-full" aria-label="Loading usage" />
        )}
        {stats && stats.totalVMs === 0 && (
          <p className="text-sm text-muted-foreground">
            This project has no VMs yet.
          </p>
        )}
        {stats && stats.totalVMs > 0 && (
          <>
            <dl className="grid grid-cols-2 gap-4 sm:grid-cols-4">
              <Total label="VMs" value={amount.format(stats.totalVMs)} />
              <Total label="vCPUs" value={amount.format(stats.resourceUsage.totalVCPUs)} />
              <Total label="Memory" value={`${amount.format(stats.resourceUsage.totalMemoryGB)} GiB`} />
              <Total label="Boot disks" value={`${amount.format(stats.resourceUsage.totalStorageGB)} GiB`} />
            </dl>
            <div>
              <h3 id="vms-by-environment" className="mb-2 text-sm font-medium">
                VMs by environment
              </h3>
              <ul
                aria-labelledby="vms-by-environment"
                className="divide-y divide-border border-y border-border text-sm"
              >
                {Object.entries(stats.vmsByEnvironment)
                  .sort(([a, countA], [b, countB]) => countB - countA || a.localeCompare(b))
                  .map(([environment, count]) => (
                    <li key={environment} className="flex justify-between gap-4 py-2">
                      <span className="min-w-0 break-words">{environment}</span>
                      <span className="tabular-nums text-muted-foreground">{count}</span>
                    </li>
                  ))}
              </ul>
            </div>
          </>
        )}
      </CardContent>
    </Card>
  );
}

function Total({ label, value }: { label: string; value: string }) {
  return (
    <div>
      <dt className="text-xs text-muted-foreground">{label}</dt>
      <dd className="mt-1 text-xl font-semibold tabular-nums">{value}</dd>
    </div>
  );
}
