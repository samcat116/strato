"use client";

import { useState } from "react";
import { Plus } from "lucide-react";
import { PageActions } from "@/components/layout/org-access-page";
import { Button } from "@/components/ui/button";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  Card,
  CardContent,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { useRoles } from "@/lib/hooks";
import { RolesTable } from "./roles-table";
import { RoleFormDialog } from "./role-form-dialog";
import type { IAMRole, IAMRoleOwnerType } from "@/types/api";

interface RolesSectionProps {
  ownerType: IAMRoleOwnerType;
  ownerId: string;
  /** Whether the current user can create/edit/delete roles (owner admin). */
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

  const [formOpen, setFormOpen] = useState(false);
  const [editingRole, setEditingRole] = useState<IAMRole | null>(null);

  const handleCreate = () => {
    setEditingRole(null);
    setFormOpen(true);
  };

  const handleEdit = (role: IAMRole) => {
    setEditingRole(role);
    setFormOpen(true);
  };

  const createButton = canManage && (
    <Button size={embedded ? "sm" : "default"} onClick={handleCreate}>
      <Plus />
      Create Role
    </Button>
  );

  return (
    <>
      {!embedded && <PageActions>{createButton}</PageActions>}
      <Card className="bg-card border-border">
        {embedded && (
          <CardHeader className="flex flex-row items-center justify-between space-y-0">
            <CardTitle
              className="text-lg font-semibold text-foreground"
              info="Roles are named sets of actions, written as Cedar permits. Bind them to members here or on projects below."
            >
              Roles
            </CardTitle>
            {createButton}
          </CardHeader>
        )}
        <CardContent>
          {!canManage && (
            <p className="text-sm text-muted-foreground mb-4">
              You need admin rights on this owner to create, edit, or delete
              them.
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
            roles={roles}
            isLoading={isLoading}
            canManage={canManage}
            onEdit={handleEdit}
          />
        </CardContent>
      </Card>

      <RoleFormDialog
        ownerType={ownerType}
        ownerId={ownerId}
        open={formOpen}
        onOpenChange={setFormOpen}
        role={editingRole}
      />
    </>
  );
}
