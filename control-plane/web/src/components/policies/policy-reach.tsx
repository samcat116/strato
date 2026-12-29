"use client";

import Link from "next/link";
import { Plus } from "lucide-react";

import { Button } from "@/components/ui/button";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { Skeleton } from "@/components/ui/skeleton";
import { useAccessPolicies } from "@/lib/hooks";
import type { AccessPolicyNameType } from "@/types/api";
import { narrowingTexts, pathOf, permissionsOf } from "./policy-model";
import { EffectBadge } from "./policy-parts";

/** The policies that reach someone, short enough for a side panel. */
export function PolicyReach({ type, id }: { type: AccessPolicyNameType; id: string }) {
  const query = useAccessPolicies({ who: `${type}/${id}` });
  const policies = (query.data ?? []).filter((policy) => !policy.ended);
  return (
    <>
      <QueryErrorNotice
        resource="policies"
        error={query.error}
        hasData={query.data !== undefined}
        onRetry={() => void query.refetch()}
      />
      {query.isLoading && <Skeleton className="h-10 w-full bg-muted" />}
      {policies.map((policy) => (
        <div key={policy.id} className="space-y-1 border-b border-border pb-2">
          <div className="flex items-center gap-2">
            <Link
              href={`/access/policies/${policy.id}`}
              className="min-w-0 flex-1 truncate font-medium text-foreground hover:underline"
            >
              {policy.name}
            </Link>
            <EffectBadge effect={policy.effect} />
          </div>
          <p className="text-xs break-words text-muted-foreground">
            {permissionsOf(policy).join(", ")} on {" "}
            {policy.where
              .map((place) => [pathOf(place), ...narrowingTexts(place)].join(" with "))
              .join(", ")}
          </p>
        </div>
      ))}
      {query.data && policies.length === 0 && (
        <p className="text-muted-foreground">
          You can see no policy for it. Without one it can&apos;t use the Strato API.
        </p>
      )}
      <Button asChild variant="ghost" size="sm" className="-ml-3">
        <Link href={`/access/policies/new?who=${type}/${id}`}>
          <Plus /> Create Policy
        </Link>
      </Button>
    </>
  );
}
