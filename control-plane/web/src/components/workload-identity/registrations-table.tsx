"use client";

import Link from "next/link";
import { useState } from "react";
import { Trash2 } from "lucide-react";
import { toast } from "sonner";
import { Card, CardContent } from "@/components/ui/card";
import { NativeSelect } from "@/components/ui/native-select";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useResourceList } from "@/components/ui/resource-list-controls";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { errorMessage } from "@/lib/errors";
import { formatDate } from "@/lib/format-time";
import { useRevokeIdentity } from "@/lib/hooks/use-workload-identity";
import { useWorkloadRegistrations } from "@/lib/hooks/use-workload-registrations";
import { confirmAction } from "@/providers/confirmation-provider";
import type { WorkloadRegistration } from "@/lib/api/platform-services";
import type { Organization } from "@/types/api";

const KINDS = {
  workload: "Workload",
  service_account: "Service account",
  vm: "VM",
  sandbox: "Sandbox",
  agent: "Agent",
};
type Kind = keyof typeof KINDS;

/** The API says "workload" for a guest too. */
function kindOf(entry: WorkloadRegistration): Kind {
  if (entry.vmId) return "vm";
  if (entry.sandboxId) return "sandbox";
  return entry.kind;
}

const nameOf = (entry: WorkloadRegistration) => entry.displayName ?? entry.agentName;

const searchText = (entry: WorkloadRegistration) => `${nameOf(entry) ?? ""} ${entry.spiffeId}`;

function consequence(kind: Kind): string {
  if (kind === "vm" || kind === "sandbox") {
    return `The ${kind === "vm" ? "VM" : "sandbox"} loses its access and its certificate for good, and can't get another identity.`;
  }
  return kind === "service_account"
    ? "Whatever signs in with it loses its access immediately. The service account stays."
    : "Whatever uses it loses its access immediately.";
}

export function RegistrationsTable({ organizations }: { organizations: Organization[] }) {
  const query = useWorkloadRegistrations();
  const revoke = useRevokeIdentity();
  const [kind, setKind] = useState<Kind | "">("");
  const entries = query.data ?? [];
  const list = useResourceList(
    kind ? entries.filter((entry) => kindOf(entry) === kind) : entries,
    searchText
  );

  const handleRevoke = async (entry: WorkloadRegistration) => {
    const confirmed = await confirmAction({
      title: "Revoke identity",
      description: `Revoke ${nameOf(entry) ?? entry.spiffeId}? ${consequence(kindOf(entry))}`,
      confirmLabel: "Revoke",
    });
    if (!confirmed) return;
    try {
      await revoke.mutateAsync(entry.id);
      toast.success("Identity revoked");
    } catch (error) {
      toast.error(errorMessage(error, "Failed to revoke the identity"));
    }
  };

  return (
    <Card>
      <CardContent>
        <QueryErrorNotice
          resource="workload registrations"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        <ResourceListControls label="registrations" {...list.controls}>
          <NativeSelect
            aria-label="Kind"
            className="w-44"
            value={kind}
            onChange={(event) => {
              setKind(event.target.value as Kind | "");
              list.controls.onPageChange(1);
            }}
          >
            <option value="">All kinds</option>
            {Object.entries(KINDS).map(([value, label]) => (
              <option key={value} value={value}>
                {label}
              </option>
            ))}
          </NativeSelect>
        </ResourceListControls>
        <ResourceTable
          columns={["Identity", "Kind", "Organization", "Registered"]}
          isLoading={query.isLoading}
          isEmpty={list.pageItems.length === 0}
          emptyMessage="No registrations found."
        >
          {list.pageItems.map((entry) => {
            const entryKind = kindOf(entry);
            return (
              <TableRow key={entry.id}>
                <TableCell>
                  <Identity entry={entry} />
                </TableCell>
                <TableCell className="text-foreground/80">{KINDS[entryKind]}</TableCell>
                <TableCell className="text-foreground/80">
                  {organizations.find(({ id }) => id === entry.organizationId)?.name ?? "—"}
                </TableCell>
                <TableCell className="text-muted-foreground">
                  {entry.createdAt ? formatDate(entry.createdAt) : "—"}
                </TableCell>
                <TableCell className="text-right">
                  {/* An agent is removed on its own page, with what runs on it. */}
                  {entryKind !== "agent" && (
                    <RowAction
                      icon={Trash2}
                      label={`Revoke ${nameOf(entry) ?? entry.spiffeId}`}
                      title="Revoke"
                      destructive
                      busy={revoke.isPending && revoke.variables === entry.id}
                      onClick={() => void handleRevoke(entry)}
                    />
                  )}
                </TableCell>
              </TableRow>
            );
          })}
        </ResourceTable>
      </CardContent>
    </Card>
  );
}

function Identity({ entry }: { entry: WorkloadRegistration }) {
  const name = nameOf(entry);
  const href = entry.vmId
    ? `/vms/${entry.vmId}`
    : entry.sandboxId
      ? `/sandboxes/${entry.sandboxId}`
      : undefined;
  return (
    <>
      {name && (
        <div className="font-medium">
          {href ? (
            <Link href={href} className="hover:underline">
              {name}
            </Link>
          ) : (
            name
          )}
        </div>
      )}
      <code className="text-xs break-all text-muted-foreground">{entry.spiffeId}</code>
    </>
  );
}
