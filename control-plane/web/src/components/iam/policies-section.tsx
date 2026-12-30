"use client";

import { useState } from "react";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  Card,
  CardContent,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { usePolicies } from "@/lib/hooks";
import { ReplacedByPolicies } from "./older-rules";
import { PoliciesTable } from "./policies-table";
import { PolicyFormDialog } from "./policy-form-dialog";
import type { IAMPolicy, IAMRuleOwnerType } from "@/types/api";

interface PoliciesSectionProps {
  ownerType: IAMRuleOwnerType;
  ownerId: string;
  /** Whether the current user can edit and delete policies (owner admin). */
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

  const [editingPolicy, setEditingPolicy] = useState<IAMPolicy | null>(null);

  // Nothing new can be added here, so an empty list has nothing to say.
  if (embedded && policies.length === 0 && !error) return null;

  return (
    <>
      <Card className="bg-card border-border">
        {embedded && (
          <CardHeader>
            <CardTitle
              className="text-lg font-semibold text-foreground"
              info="Cedar rules for everything in here, from before there were policies. A forbid always wins."
            >
              Custom Cedar Policies
            </CardTitle>
          </CardHeader>
        )}
        <CardContent>
          <ReplacedByPolicies what="Custom Cedar policies" />
          {!canManage && (
            <p className="text-sm text-muted-foreground mb-4">
              You need admin rights here to change them.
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
            onEdit={setEditingPolicy}
          />
        </CardContent>
      </Card>

      {editingPolicy && (
        <PolicyFormDialog
          ownerType={ownerType}
          ownerId={ownerId}
          policy={editingPolicy}
          onClose={() => setEditingPolicy(null)}
        />
      )}
    </>
  );
}
