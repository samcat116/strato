"use client";

import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { confirmAction } from "@/providers/confirmation-provider";

import Link from "next/link";
import { useState } from "react";
import { Trash2 } from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { CopyButton } from "@/components/ui/copy-button";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import { TableCell, TableRow } from "@/components/ui/table";
import {
  projectMemberErrorMessage,
  useBindableRoles,
  useRevokeProjectWorkload,
  useSetProjectWorkloadRole,
} from "@/lib/hooks";
import { warnAboutGrantCeilings } from "@/lib/grant-ceilings";
import type { ProjectVMPrincipal, ProjectWorkloadGrant } from "@/types/api";
import { toast } from "sonner";

interface VMGrantsTableProps {
  projectId: string;
  vms: ProjectVMPrincipal[];
  grants: ProjectWorkloadGrant[];
  isLoading?: boolean;
  canManage: boolean;
}

export function VMGrantsTable({
  projectId,
  vms,
  grants,
  isLoading,
  canManage,
}: VMGrantsTableProps) {
  const { data: roles = [], isLoading: rolesLoading } = useBindableRoles(
    "project",
    canManage ? projectId : ""
  );
  const setRole = useSetProjectWorkloadRole(projectId);
  const revoke = useRevokeProjectWorkload(projectId);
  const [pendingId, setPendingId] = useState<string | null>(null);
  const grantsByPrincipal = new Map(
    grants.map((grant) => [grant.registrationId, grant])
  );

  const handleRoleChange = async (vm: ProjectVMPrincipal, role: string) => {
    const principalId = vm.instanceIdentityPrincipalId;
    if (!principalId || role === grantsByPrincipal.get(principalId)?.role) return;
    const roleName = roles.find((candidate) => candidate.id === role)?.name ?? role;
    setPendingId(principalId);
    try {
      const result = await setRole.mutateAsync({
        registrationId: principalId,
        role,
      });
      toast.success(`Assigned the ${roleName} role to ${vm.name}`);
      warnAboutGrantCeilings(result, `${vm.name}'s ${roleName} role`);
    } catch (error) {
      toast.error(
        projectMemberErrorMessage(error, "Failed to update instance access")
      );
    } finally {
      setPendingId(null);
    }
  };

  const handleRevoke = async (
    vm: ProjectVMPrincipal,
    grant: ProjectWorkloadGrant
  ) => {
    if (!await confirmAction(`Revoke ${vm.name}'s ${grant.roleDisplayName} role?`)) {
      return;
    }
    setPendingId(grant.registrationId);
    try {
      await revoke.mutateAsync(grant.registrationId);
      toast.success(`Revoked ${vm.name}'s project access`);
    } catch (error) {
      toast.error(
        projectMemberErrorMessage(error, "Failed to revoke instance access")
      );
    } finally {
      setPendingId(null);
    }
  };

  return (
    <ResourceTable
      columns={["VM", "Identity", "Role"]}
      isLoading={isLoading}
      isEmpty={vms.length === 0}
      emptyMessage="This project has no VMs to grant access to."
      hasActions={canManage}
    >
      {vms.map((vm) => {
        const principalId = vm.instanceIdentityPrincipalId;
        const grant = principalId
          ? grantsByPrincipal.get(principalId)
          : undefined;
        const isPending = pendingId === principalId;
        const identityAvailable = !!principalId && !!vm.spiffeId;
        const identityRevoked = vm.instanceIdentityStatus === "revoked";

        return (
          <TableRow key={vm.id}>
            <TableCell>
              <Link
                href={`/vms/${vm.id}`}
                className="font-medium text-info hover:text-info hover:underline"
              >
                {vm.name}
              </Link>
            </TableCell>
            <TableCell>
              {identityAvailable ? (
                <div className="flex max-w-sm items-center gap-1">
                  <code className="truncate text-xs text-muted-foreground">
                    {vm.spiffeId}
                  </code>
                  <CopyButton
                    value={vm.spiffeId!}
                    label={`Copy ${vm.name}'s SPIFFE ID`}
                    toastMessage="SPIFFE ID copied"
                  />
                </div>
              ) : (
                <Badge
                  variant="outline"
                  className={
                    identityRevoked
                      ? "border-destructive/60 bg-destructive/10 text-destructive"
                      : "border-border bg-muted text-muted-foreground"
                  }
                >
                  {identityRevoked ? "Revoked" : "Unavailable"}
                </Badge>
              )}
            </TableCell>
            <TableCell>
              {canManage && identityAvailable ? (
                <Select
                  value={grant?.role}
                  onValueChange={(role) => handleRoleChange(vm, role)}
                  disabled={isPending || rolesLoading}
                >
                  <SelectTrigger className="w-40 bg-background border-border text-foreground">
                    <SelectValue
                      placeholder={grant?.roleDisplayName ?? "No role"}
                    />
                  </SelectTrigger>
                  <SelectContent className="bg-card border-border">
                    {roles.map((role) => (
                      <SelectItem key={role.id} value={role.id}>
                        {role.name}
                      </SelectItem>
                    ))}
                  </SelectContent>
                </Select>
              ) : grant ? (
                <Badge variant="secondary">{grant.roleDisplayName}</Badge>
              ) : (
                <span className="text-sm text-muted-foreground">No role</span>
              )}
            </TableCell>
            {canManage && (
              <TableCell className="text-right">
                {grant && (
                  <RowAction
                    icon={Trash2}
                    label={`Revoke ${vm.name}'s project role`}
                    title="Revoke"
                    onClick={() => handleRevoke(vm, grant)}
                    destructive
                    busy={isPending}
                  />
                )}
              </TableCell>
            )}
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
