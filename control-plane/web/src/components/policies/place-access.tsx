"use client";

import Link from "next/link";
import { Plus } from "lucide-react";

import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ApiError } from "@/lib/api/client";
import { useAccessPolicies, usePermissions } from "@/lib/hooks";
import type { IAMNodeType } from "@/types/api";
import { CheckAccess } from "./check-access";
import { PolicyTable } from "./policy-table";
import { typeName } from "./policy-model";

/** Every policy that reaches a place, wherever it is set. Blocks come apart. */
export function PlaceAccess({ type, id }: { type: IAMNodeType; id: string }) {
  const query = useAccessPolicies({ where: `${type}/${id}` });
  const { permissions } = usePermissions([
    { key: "set_policy", action: "iam:setPolicy", node: { type, id } },
  ]);
  const active = (query.data ?? []).filter((policy) => !policy.ended);
  const blocks = active.filter((policy) => policy.effect === "block");
  const noun = typeName(type);

  // Reading policies is a permission of its own, so many people can't.
  if (query.error instanceof ApiError && query.error.status === 403) {
    return (
      <Card>
        <CardHeader>
          <CardTitle className="text-lg">Access</CardTitle>
        </CardHeader>
        <CardContent>
          <p className="text-sm text-muted-foreground">
            You may not see who can reach this {noun}. An admin can.
          </p>
        </CardContent>
      </Card>
    );
  }

  return (
    <div className="space-y-6">
      <QueryErrorNotice
        resource="policies"
        error={query.error}
        hasData={query.data !== undefined}
        onRetry={() => void query.refetch()}
      />
      <Card>
        <CardHeader className="flex flex-row items-center justify-between">
          <CardTitle
            className="text-lg"
            info={`Every policy that covers this ${noun}, wherever it is set.`}
          >
            Who can reach this {noun}
          </CardTitle>
          <div className="flex flex-wrap justify-end gap-2">
            <CheckAccess type={type} id={id} />
            {permissions.set_policy && (
              <Button asChild size="sm">
                <Link href={`/access/policies/new?where=${type}/${id}`}>
                  <Plus /> Create Policy
                </Link>
              </Button>
            )}
          </div>
        </CardHeader>
        <CardContent>
          <PolicyTable
            policies={active.filter((policy) => policy.effect === "allow")}
            isLoading={query.isLoading}
            emptyMessage={`No policy gives access to this ${noun}.`}
          />
        </CardContent>
      </Card>
      {blocks.length > 0 && (
        <Card>
          <CardHeader>
            <CardTitle
              className="text-lg"
              info="Blocks win over everything above, for admins too."
            >
              What is blocked here
            </CardTitle>
          </CardHeader>
          <CardContent>
            <PolicyTable policies={blocks} emptyMessage="Nothing is blocked." />
          </CardContent>
        </Card>
      )}
    </div>
  );
}

/** What the policies let a machine do, or keep it from. */
export function MachineAccess({ type, id }: { type: "virtual_machine" | "sandbox"; id: string }) {
  const query = useAccessPolicies({ who: `${type}/${id}` });
  const noun = typeName(type);
  return (
    <Card>
      <CardHeader className="flex flex-row items-center justify-between">
        <CardTitle
          className="text-lg"
          info={`The policies that name this ${noun}. Whatever runs in it can use them.`}
        >
          What this {noun} may do
        </CardTitle>
        <Button asChild size="sm" variant="outline">
          <Link href={`/access/policies/new?who=${type}/${id}`}>
            <Plus /> Create Policy
          </Link>
        </Button>
      </CardHeader>
      <CardContent className="space-y-4">
        <QueryErrorNotice
          resource="policies"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        <PolicyTable
          policies={(query.data ?? []).filter((policy) => !policy.ended)}
          isLoading={query.isLoading}
          emptyMessage={`You can see no policy that names this ${noun}.`}
        />
      </CardContent>
    </Card>
  );
}
