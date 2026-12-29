"use client";

import { useEffect, useState } from "react";

import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { CheckboxField } from "@/components/ui/checkbox-field";
import { ApiError } from "@/lib/api/client";
import { errorMessage } from "@/lib/errors";
import { useAccessPolicyPreview } from "@/lib/hooks";
import type { AccessPolicyPreviewRequest } from "@/types/api";
import {
  createRequest,
  endText,
  isNarrowed,
  permissionLabel,
  unlabeledOf,
  type PolicyDraft,
} from "./policy-model";

const PREVIEW_DELAY = 400;

const count = (number: number, one: string, many = `${one}s`) =>
  `${number} ${number === 1 ? one : many}`;

/** What the policy would do, before it is saved. */
export function PolicySummary({
  draft,
  replaces,
  locksLabels,
  onLocksLabelsChange,
  missing,
}: {
  draft: PolicyDraft;
  replaces?: string;
  /** Whether saving also locks the labels that the policy depends on. */
  locksLabels: boolean;
  onLocksLabelsChange: (locks: boolean) => void;
  /** Why there is nothing to show yet. */
  missing: string | null;
}) {
  const request = JSON.stringify(
    missing
      ? null
      : {
          // The answer doesn't depend on the name, which may not be there yet.
          ...createRequest({ ...draft, name: draft.name || "unnamed-policy", description: "" }),
          ...(replaces && { replaces }),
          ...(!locksLabels && { lockLabelKeys: [] }),
        }
  );
  const [asked, setAsked] = useState(request);
  useEffect(() => {
    const timer = setTimeout(() => setAsked(request), PREVIEW_DELAY);
    return () => clearTimeout(timer);
  }, [request]);
  const { data, error, isLoading } = useAccessPolicyPreview(
    JSON.parse(asked) as AccessPolicyPreviewRequest | null
  );
  const blocks = draft.effect === "block";
  const narrowed = draft.where.filter(isNarrowed).length;
  const unlabeled = unlabeledOf(draft);
  const same = [...new Set(draft.where.flatMap(({ sameLabels = [] }) => sameLabels))];
  const lockedKeys = data?.lockedLabelKeys ?? [];
  // Who may not lock them gets a refusal, and has to be able to say no.
  const asksAboutLocks =
    !missing &&
    (!locksLabels ||
      (error
        ? blocks &&
          error instanceof ApiError &&
          error.status === 403 &&
          (narrowed > 0 || !!draft.when?.trim())
        : lockedKeys.length > 0));

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-base">What this policy does</CardTitle>
      </CardHeader>
      <CardContent className="space-y-3 text-sm" aria-live="polite">
        {missing ? (
          <p className="text-muted-foreground">{missing}</p>
        ) : error ? (
          <p className="text-destructive">{errorMessage(error, "There is no preview")}</p>
        ) : isLoading || !data ? (
          <p className="text-muted-foreground">Checking…</p>
        ) : (
          <>
            <p>
              {blocks ? "Blocks " : "Gives "}
              {data.people == null
                ? "everyone"
                : [
                    data.people > 0 && count(data.people, "person", "people"),
                    data.machines! > 0 && count(data.machines!, "machine"),
                  ]
                    .filter(Boolean)
                    .join(" and ") || "nobody yet"}
              {draft.except.length > 0 && ", with exceptions,"}
              {blocks ? " from " : " "}
              {count(data.actions.length, "permission")} in{" "}
              {count(draft.where.length, "place")} and everything inside
              {draft.until ? `, until ${endText(draft.until)}` : ", with no end"}.
            </p>
            <details>
              <summary className="cursor-pointer text-muted-foreground">
                See the permissions
              </summary>
              <ul className="mt-2 columns-2 gap-4 text-xs">
                {data.actions.map((action) => (
                  <li key={action} title={action}>
                    {permissionLabel(action)}
                  </li>
                ))}
              </ul>
            </details>
            {narrowed > 0 && (
              <p>
                {narrowed < draft.where.length ? "In some of the places it" : "It"} counts only for
                resources with the labels{" "}
                {unlabeled === "block"
                  ? "and for those that lack one."
                  : unlabeled === "allow"
                    ? "and not for those that lack one."
                    : "and gives no permission to create new ones there."}
              </p>
            )}
            {blocks && same.length > 0 && (
              <p>
                &quot;Same {same[0]}&quot; blocks people from what has their own {same[0]}. To keep
                them out of everything else, allow it with &quot;Same {same[0]}&quot; instead.
              </p>
            )}
            {draft.when?.trim() && <p>It counts only when the condition is true.</p>}
            {(data.affected.length > 0 || data.hiddenAffected > 0) && (
              <div>
                <p className="font-medium">
                  {blocks ? "It takes permissions from" : "These take permissions from it"}
                </p>
                <ul className="mt-1 space-y-1 text-muted-foreground">
                  {data.affected.map((other) => (
                    <li key={other.id}>
                      <span className="text-foreground">{other.name}</span>
                      {other.conditional && " (in some cases)"}: {summarized(other.actions)}
                    </li>
                  ))}
                  {data.hiddenAffected > 0 && (
                    <li>{data.hiddenAffected} more that you can&apos;t see</li>
                  )}
                </ul>
              </div>
            )}
          </>
        )}
        {asksAboutLocks && (
          <CheckboxField
            id="lock-labels"
            label="Lock the labels it depends on"
            hint={locksLabels && !error ? lockedKeys.join(", ") : undefined}
            info="Only people who may change labels at the policy's organizations and folders can then change these. Without the lock, a project's admin could relabel something to get around the policy."
            checked={locksLabels}
            onCheckedChange={onLocksLabelsChange}
          />
        )}
      </CardContent>
    </Card>
  );
}

function summarized(actions: string[]): string {
  return actions.length > 4
    ? count(actions.length, "permission")
    : actions.map(permissionLabel).join(", ");
}
