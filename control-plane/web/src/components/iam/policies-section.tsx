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
import { usePolicies } from "@/lib/hooks";
import { PoliciesTable } from "./policies-table";
import { PolicyFormDialog } from "./policy-form-dialog";
import type { IAMPolicy, IAMRoleOwnerType } from "@/types/api";

interface PoliciesSectionProps {
  ownerType: IAMRoleOwnerType;
  ownerId: string;
  /** Whether the current user can create/edit/delete policies (owner admin). */
  canManage: boolean;
  /** Set where the page has other sections, so this one needs its own title. */
  embedded?: boolean;
}

export function PoliciesSection({
  ownerType,
  ownerId,
  canManage,
  embedded = false,
}: PoliciesSectionProps) {
  const {
    data: policies = [],
    isLoading,
    isLoadingError,
    error,
    refetch,
  } = usePolicies(ownerType, ownerId);

  const [formOpen, setFormOpen] = useState(false);
  const [editingPolicy, setEditingPolicy] = useState<IAMPolicy | null>(null);

  const handleCreate = () => {
    setEditingPolicy(null);
    setFormOpen(true);
  };

  const handleEdit = (policy: IAMPolicy) => {
    setEditingPolicy(policy);
    setFormOpen(true);
  };

  const createButton = canManage && (
    <Button size={embedded ? "sm" : "default"} onClick={handleCreate}>
      <Plus />
      Create Policy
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
              info="Authored Cedar permits and forbids scoped to this owner's subtree. A forbid ceilings access even over a role grant."
            >
              Policies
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
            resource="policies"
            error={error}
            hasData={!isLoadingError}
            onRetry={() => void refetch()}
          />
          <PoliciesTable
            ownerType={ownerType}
            ownerId={ownerId}
            policies={policies}
            isLoading={isLoading}
            canManage={canManage}
            onEdit={handleEdit}
          />
        </CardContent>
      </Card>

      <PolicyFormDialog
        ownerType={ownerType}
        ownerId={ownerId}
        open={formOpen}
        onOpenChange={setFormOpen}
        policy={editingPolicy}
      />
    </>
  );
}
