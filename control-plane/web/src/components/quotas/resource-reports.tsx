"use client";

import { useState, type ReactNode } from "react";
import Link from "next/link";
import { useQuery } from "@tanstack/react-query";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogHeader,
  DialogTitle,
  DialogContent,
  DialogDescription,
} from "@/components/ui/dialog";
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  resourceReportsApi,
  type Inventory,
  type Summary,
  type Usage,
} from "@/lib/api/resource-reports";

const number = new Intl.NumberFormat(undefined, { maximumFractionDigits: 2 });
function Breakdown({ title, counts }: { title: string; counts: Record<string, number> }) {
  return (
    <div className="rounded-md border p-3">
      <h4 className="mb-2 font-medium">{title}</h4>
      {Object.keys(counts).length === 0 && <p className="text-muted-foreground">No VMs</p>}
      <dl className="max-h-40 space-y-1 overflow-auto">
        {Object.entries(counts).map(([label, count]) => (
          <div key={label} className="flex justify-between gap-4">
            <dt className="break-all">{label}</dt>
            <dd>{number.format(count)}</dd>
          </div>
        ))}
      </dl>
    </div>
  );
}

function ReportTable({ headers, rows }: { headers: string[]; rows: ReactNode[][] }) {
  return (
    <Table>
      <TableHeader>
        <TableRow>
          {headers.map((header) => (
            <TableHead key={header}>{header}</TableHead>
          ))}
        </TableRow>
      </TableHeader>
      <TableBody>
        {rows.length ? (
          rows.map((row, i) => (
            <TableRow key={i}>
              {row.map((value, j) => (
                <TableCell key={headers[j]}>{value}</TableCell>
              ))}
            </TableRow>
          ))
        ) : (
          <TableRow>
            <TableCell colSpan={headers.length}>No entries</TableCell>
          </TableRow>
        )}
      </TableBody>
    </Table>
  );
}

function UsageDetails({ usage }: { usage: Usage }) {
  const rows = [
    ["vcpus", "vCPUs", "maxVCPUs"],
    ["memoryGB", "Memory (GiB)", "maxMemoryGB"],
    ["storageGB", "Storage (GiB)", "maxStorageGB"],
    ["vms", "VMs", "maxVMs"],
    ["sandboxes", "Sandboxes", "maxSandboxes"],
    ["volumes", "Volumes", "maxVolumes"],
    ["networks", "Networks", "maxNetworks"],
    ["loadBalancers", "Load balancers", "maxLoadBalancers"],
    ["objectStorageGB", "Object storage (GiB)", "maxObjectStorageGB"],
  ] as const;
  return (
    <>
      <ReportTable
        headers={["Resource", "Reserved", "Actual", "Limit"]}
        rows={rows.flatMap(([key, label, limit]) => {
          const reserved = usage.reserved[key],
            actual = usage.actual[key],
            maximum = usage.limits[limit];
          if (reserved == null || actual == null) return [];
          const scopedOut =
            usage.environment &&
            (key === "networks" || key === "loadBalancers" || key === "objectStorageGB");
          return [
            [
              label,
              number.format(reserved),
              number.format(actual),
              scopedOut ? "N/A" : maximum == null ? "Unlimited" : number.format(maximum),
            ],
          ];
        })}
      />
      <div className="grid gap-3 sm:grid-cols-2">
        <Breakdown title="VMs by environment" counts={usage.vmsByEnvironment} />
        <Breakdown title="VMs by status" counts={usage.vmsByStatus} />
      </div>
    </>
  );
}

function Compliance({ summary }: { summary: Summary }) {
  const { resourceUsage: usage, quotaCompliance, hierarchyStats: stats } = summary;
  const measure = (
    value: Summary["quotaCompliance"][number]["cpuCompliance"],
    enabled: boolean
  ) => (
    <span className={enabled && value.percentage > 100 ? "font-semibold text-destructive" : ""}>
      {value.used} / {value.limit} ({number.format(value.percentage)}%)
      {enabled && value.percentage > 100 ? " · Over limit" : ""}
    </span>
  );
  return (
    <>
      <dl className="grid grid-cols-2 gap-3 sm:grid-cols-4">
        {Object.entries({
          VMs: usage.totalVMs,
          vCPUs: usage.totalVCPUs,
          "Memory (GiB)": usage.totalMemoryGB,
          "Storage (GiB)": usage.totalStorageGB,
        }).map(([label, n]) => (
          <div className="rounded-md border p-3" key={label}>
            <dt className="text-muted-foreground">{label}</dt>
            <dd className="text-xl font-semibold">{number.format(n)}</dd>
          </div>
        ))}
      </dl>
      <p>
        {stats.totalOUs} folders · {stats.totalProjects} projects · {stats.totalQuotas} quotas ·
        Maximum depth {stats.maxDepth}
      </p>
      <h3 className="font-semibold">Quota compliance</h3>
      <ReportTable
        headers={["Quota", "Scope", "vCPUs", "Memory (GiB)", "VMs"]}
        rows={quotaCompliance.map((q) => [
          q.quotaName + (q.isEnabled ? "" : " (disabled)"),
          [q.scope === "organizational_unit" ? "folder" : q.scope, q.environment]
            .filter(Boolean)
            .join(" · "),
          measure(q.cpuCompliance, q.isEnabled),
          measure(q.memoryCompliance, q.isEnabled),
          measure(q.vmCompliance, q.isEnabled),
        ])}
      />
    </>
  );
}

function InventoryDetails({ inventory }: { inventory: Inventory }) {
  const { summary, vms, projects, organizationalUnits, quotas } = inventory;
  const names = new Map(projects.map((project) => [project.id, project.name]));
  const link = (kind: string, item: { id?: string; name: string }) =>
    item.id ? (
      <Link className="underline" href={`/${kind}/${item.id}`}>
        {item.name}
      </Link>
    ) : (
      item.name
    );
  return (
    <>
      <div className="grid gap-3 sm:grid-cols-3">
        <Breakdown title="VMs by project" counts={summary.vmsByProject} />
        <Breakdown title="VMs by environment" counts={summary.vmsByEnvironment} />
        <Breakdown title="VMs by status" counts={summary.vmsByStatus} />
      </div>
      <h3 className="font-semibold">Resource inventory</h3>
      <details>
        <summary className="cursor-pointer">Virtual machines ({vms.length})</summary>
        <ReportTable
          headers={["VM", "Project", "Environment", "Status", "vCPUs"]}
          rows={vms.map((vm) => [
            link("vms", vm),
            names.get(vm.projectId) ?? vm.projectId,
            vm.environment,
            vm.status,
            vm.cpu,
          ])}
        />
      </details>
      <details>
        <summary className="cursor-pointer">Projects ({projects.length})</summary>
        <ReportTable
          headers={["Project", "Path", "Environments"]}
          rows={projects.map((project) => [
            link("projects", project),
            project.path,
            project.environments.join(", "),
          ])}
        />
      </details>
      <details>
        <summary className="cursor-pointer">Folders ({organizationalUnits.length})</summary>
        <ReportTable
          headers={["Folder", "Path", "Depth"]}
          rows={organizationalUnits.map((folder) => [
            link("folders", folder),
            folder.path,
            folder.depth,
          ])}
        />
      </details>
      <details>
        <summary className="cursor-pointer">Quotas ({quotas.length})</summary>
        <ReportTable
          headers={["Quota", "Scope", "Environment", "Status"]}
          rows={quotas.map((q) => [
            q.name,
            q.entityType === "ou" ? "folder" : q.entityType,
            q.environment ?? "All",
            q.isEnabled ? "Enabled" : "Disabled",
          ])}
        />
      </details>
    </>
  );
}

function ReportBody<T>({
  request,
  id,
  resource,
  render,
}: {
  request: (id: string, signal: AbortSignal) => Promise<T>;
  id: string;
  resource: string;
  render: (data: T) => ReactNode;
}) {
  const query = useQuery({
    queryKey: ["resource-report", resource, id],
    queryFn: ({ signal }) => request(id, signal),
    staleTime: 0,
  });
  return (
    <>
      <QueryErrorNotice
        resource={resource}
        error={query.error}
        hasData={!!query.data}
        onRetry={() => void query.refetch()}
      />
      {query.isFetching && <p role="status">Loading {resource}…</p>}
      {query.data && render(query.data)}
    </>
  );
}

export function ResourceReport({
  id,
  name,
  kind,
}: {
  id: string;
  name: string;
  kind: "organization" | "quota";
}) {
  const [open, setOpen] = useState(false);
  const organization = kind === "organization";
  return (
    <Dialog open={open} onOpenChange={setOpen}>
      <Button variant="outline" size="sm" onClick={() => setOpen(true)}>
        {organization ? "Organization report" : "View usage"}
      </Button>
      <DialogContent size={organization ? "xl" : "lg"}>
        <DialogHeader>
          <DialogTitle>
            {name} · {organization ? "Resource report" : "Quota usage"}
          </DialogTitle>
          <DialogDescription>
            {organization
              ? "Inventory totals reflect your access. Quotas measure everything in their scope."
              : "Compare reservations with measured usage across this quota’s scope."}
          </DialogDescription>
        </DialogHeader>
        {open && (
          <div className="min-h-0 space-y-4 overflow-y-auto text-sm tabular-nums">
            {organization ? (
              <>
                <ReportBody
                  request={resourceReportsApi.summary}
                  id={id}
                  resource="organization summary"
                  render={(summary) => <Compliance summary={summary} />}
                />
                <ReportBody
                  request={resourceReportsApi.inventory}
                  id={id}
                  resource="inventory"
                  render={(inventory) => <InventoryDetails inventory={inventory} />}
                />
              </>
            ) : (
              <ReportBody
                request={resourceReportsApi.usage}
                id={id}
                resource="quota usage"
                render={(usage) => <UsageDetails usage={usage} />}
              />
            )}
          </div>
        )}
      </DialogContent>
    </Dialog>
  );
}
