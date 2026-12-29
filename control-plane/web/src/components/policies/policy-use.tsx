"use client";

import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { useAccessPolicyUsage } from "@/lib/hooks";
import type { AccessPolicy } from "@/types/api";
import { DAYS_UNTIL_UNUSED, dayText, lastUsedText, permissionLabel } from "./policy-model";

/**
 * When a policy was last used, and which of its permissions nobody needs. It only
 * offers to take them out: some access is for emergencies.
 */
export function PolicyUse({
  policy,
  onReduce,
}: {
  policy: AccessPolicy;
  /** Puts these permissions in the form. Left out if the viewer can't change the policy. */
  onReduce?: (permissions: string[]) => void;
}) {
  const { data, error, refetch } = useAccessPolicyUsage(policy.id);
  const less = data?.withoutUnused;

  return (
    <Card>
      <CardHeader>
        <CardTitle
          className="text-base"
          info="Counts requests that this policy allowed or blocked. Opening a page to see what you may do doesn't count."
        >
          Use
        </CardTitle>
      </CardHeader>
      <CardContent className="space-y-3 text-sm">
        <p>Last used: {lastUsedText(policy)}</p>
        <QueryErrorNotice
          resource="the use of each permission"
          error={error}
          hasData={!!data}
          onRetry={() => void refetch()}
        />
        {data && (
          <>
            {!data.enoughHistory ? (
              <p className="text-muted-foreground">
                Permissions are compared {DAYS_UNTIL_UNUSED} days after the last change to the
                policy.
              </p>
            ) : data.unused.length === 0 ? (
              <p>Every permission was used in the last {DAYS_UNTIL_UNUSED} days.</p>
            ) : (
              <p>
                {data.unused.length} of {data.actions.length} permissions weren&apos;t used in the
                last {DAYS_UNTIL_UNUSED} days.
                {policy.effect === "block" && " A block can still be needed when nobody tries."}
              </p>
            )}
            <details>
              <summary className="cursor-pointer text-muted-foreground">
                See when each was used
              </summary>
              <ul className="mt-2 space-y-1 text-xs">
                {data.actions.map(({ action, lastUsed }) => (
                  <li key={action} className="flex justify-between gap-4" title={action}>
                    <span>{permissionLabel(action)}</span>
                    <span className="text-muted-foreground">
                      {lastUsed ? dayText(lastUsed) : "Not yet"}
                    </span>
                  </li>
                ))}
              </ul>
            </details>
            {less && (
              <div className="space-y-2 border-t border-border pt-3">
                <p>Without the unused ones, it would allow only:</p>
                <p className="font-mono text-xs break-words">{less.join(", ")}</p>
                {onReduce ? (
                  <Button type="button" size="sm" variant="outline" onClick={() => onReduce(less)}>
                    Take Out the Unused
                  </Button>
                ) : (
                  policy.origin === "files" && (
                    <p className="text-muted-foreground">
                      Change <code>allow</code> in the policy&apos;s file to this list.
                    </p>
                  )
                )}
              </div>
            )}
          </>
        )}
      </CardContent>
    </Card>
  );
}
