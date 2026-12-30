"use client";

import { useState } from "react";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  Card,
  CardContent,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { useRoles } from "@/lib/hooks";
import { ReplacedByPolicies } from "./older-rules";
import { RolesTable } from "./roles-table";
import { RoleFormDialog } from "./role-form-dialog";
import type { IAMRole, IAMRuleOwnerType } from "@/types/api";

interface RolesSectionProps {
  ownerType: IAMRuleOwnerType;
  ownerId: string;
  /** Whether the current user can edit and delete roles (owner admin). */
  canManage: boolean;
  /** Set where the page has other sections, so this one needs its own title. */
  embedded?: boolean;
}

export function RolesSection({
  ownerType,
  ownerId,
  canManage,
  embedded = false,
}: RolesSectionProps) {
  const { data: roles = [], isLoading, isLoadingError, error, refetch } = useRoles(ownerType, ownerId);

  const [editingRole, setEditingRole] = useState<IAMRole | null>(null);
  const custom = roles.filter((role) => !role.managed);

  // Nothing new can be added here, so an empty list has nothing to say.
  if (embedded && custom.length === 0 && !error) return null;

  return (
    <>
      <Card className="bg-card border-border">
        {embedded && (
          <CardHeader>
            <CardTitle
              className="text-lg font-semibold text-foreground"
              info="Named sets of actions, from before there were policies."
            >
              Custom Roles
            </CardTitle>
          </CardHeader>
        )}
        <CardContent>
          {custom.length > 0 && <ReplacedByPolicies what="Custom roles" />}
          {!canManage && (
            <p className="text-sm text-muted-foreground mb-4">
              You need admin rights here to change them.
            </p>
          )}
          <QueryErrorNotice
            resource="roles"
            error={error}
            hasData={!isLoadingError}
            onRetry={() => void refetch()}
          />
          <RolesTable
            ownerType={ownerType}
            ownerId={ownerId}
            roles={embedded ? custom : roles}
            isLoading={isLoading}
            canManage={canManage}
            onEdit={setEditingRole}
          />
        </CardContent>
      </Card>

      {editingRole && (
        <RoleFormDialog
          ownerType={ownerType}
          ownerId={ownerId}
          role={editingRole}
          onClose={() => setEditingRole(null)}
        />
      )}
    </>
  );
}
