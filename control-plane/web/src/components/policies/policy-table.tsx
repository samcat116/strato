"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { Eye, Pencil, Trash2 } from "lucide-react";
import { toast } from "sonner";

import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { errorMessage } from "@/lib/errors";
import { formatRelative } from "@/lib/format-time";
import { useDeleteAccessPolicy } from "@/lib/hooks";
import type { AccessPolicy } from "@/types/api";
import { confirmDelete } from "./policy-editor";
import { lastDay, lastUsedText, permissionsOf, sourceLabel } from "./policy-model";
import { EffectBadge, NameList } from "./policy-parts";

/** Policies, one per row, with what the viewer may do about each. */
export function PolicyTable({
  policies,
  isLoading,
  emptyMessage,
}: {
  policies: AccessPolicy[];
  isLoading?: boolean;
  emptyMessage: string;
}) {
  const router = useRouter();
  const remove = useDeleteAccessPolicy();

  const deletePolicy = async (policy: AccessPolicy) => {
    if (!(await confirmDelete(policy))) return;
    try {
      await remove.mutateAsync(policy.id);
      toast.success(`Deleted ${policy.name}`);
    } catch (error) {
      toast.error(errorMessage(error, "The policy couldn't be deleted"));
    }
  };

  return (
    <ResourceTable
      columns={["Policy", "Permissions", "Who", "Where", "Until", "Last Used"]}
      isLoading={isLoading}
      isEmpty={policies.length === 0}
      emptyMessage={emptyMessage}
    >
      {policies.map((policy) => (
        <TableRow key={policy.id}>
          <TableCell className="min-w-44 align-top whitespace-normal">
            <Link
              href={`/access/policies/${policy.id}`}
              className="font-medium text-foreground hover:underline"
            >
              {policy.name}
            </Link>
            <Small>{policy.description}</Small>
            <Small>{sourceLabel(policy)}</Small>
          </TableCell>
          <TableCell className="min-w-52 align-top whitespace-normal">
            <div className="flex items-start gap-2">
              <EffectBadge effect={policy.effect} />
              <Permissions policy={policy} />
            </div>
          </TableCell>
          <TableCell className="align-top whitespace-normal">
            {policy.everyone ? "Everyone" : <NameList names={policy.who} />}
            {policy.except.length > 0 && (
              <div className="mt-1">
                <span className="text-xs text-muted-foreground">Except</span>
                <NameList names={policy.except} />
              </div>
            )}
          </TableCell>
          <TableCell className="align-top whitespace-normal">
            <NameList names={policy.where} />
            {policy.hiddenPlaces > 0 && (
              <Small>and {policy.hiddenPlaces} you can&apos;t see</Small>
            )}
          </TableCell>
          <TableCell className="align-top">
            {policy.until ? (
              <>
                {policy.ended ? "Ended " : ""}
                {lastDay(policy.until)}
                <Small>{formatRelative(policy.until)}</Small>
              </>
            ) : (
              "No end"
            )}
            {policy.when && <Small>Only when a condition is true</Small>}
          </TableCell>
          <TableCell className="align-top whitespace-normal">{lastUsedText(policy)}</TableCell>
          <TableCell className="text-right align-top">
            <div className="flex justify-end gap-1">
              <RowAction
                icon={policy.canChange ? Pencil : Eye}
                label={`${policy.canChange ? "Edit" : "View"} ${policy.name}`}
                title={policy.canChange ? "Edit" : "View"}
                onClick={() => router.push(`/access/policies/${policy.id}`)}
              />
              {policy.canChange && (
                <RowAction
                  icon={Trash2}
                  label={`Delete ${policy.name}`}
                  title="Delete"
                  destructive
                  busy={remove.isPending && remove.variables === policy.id}
                  onClick={() => void deletePolicy(policy)}
                />
              )}
            </div>
          </TableCell>
        </TableRow>
      ))}
    </ResourceTable>
  );
}

function Small({ children }: { children?: React.ReactNode }) {
  if (!children) return null;
  return <p className="text-xs text-muted-foreground">{children}</p>;
}

function Permissions({ policy }: { policy: AccessPolicy }) {
  const permissions = permissionsOf(policy);
  const shown = permissions.length > 4 ? permissions.slice(0, 3) : permissions;
  return (
    <span className="min-w-0" title={policy.permissions.join(", ") || undefined}>
      {shown.join(", ")}
      {shown.length < permissions.length && (
        <span className="text-muted-foreground"> and {permissions.length - shown.length} more</span>
      )}
    </span>
  );
}
