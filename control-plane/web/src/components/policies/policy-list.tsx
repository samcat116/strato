"use client";

import { useMemo, useState } from "react";
import Link from "next/link";
import { useSearchParams } from "next/navigation";
import { Plus } from "lucide-react";

import { PageActions } from "@/components/layout/org-access-page";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { NativeSelect } from "@/components/ui/native-select";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useResourceList } from "@/components/ui/resource-list-controls";
import { useAccessPolicies } from "@/lib/hooks";
import type { AccessPolicy } from "@/types/api";
import { DAYS_UNTIL_UNUSED, isUnused, pathOf, permissionsOf, typeLabel } from "./policy-model";
import { PolicyTable } from "./policy-table";

type Show = "active" | "unused" | "ended" | "all";

/** What a search looks through. */
function searchText(policy: AccessPolicy): string {
  return [
    policy.name,
    policy.description,
    ...policy.permissions,
    ...permissionsOf(policy),
    ...(policy.everyone ? ["everyone"] : []),
    ...[...policy.who, ...policy.except, ...policy.where].map(pathOf),
  ].join(" ");
}

function ShowAll() {
  return (
    <Button asChild variant="outline" size="sm">
      <Link href="/access/policies">Show All Policies</Link>
    </Button>
  );
}

/** The organization's policies, or with `?who=type/ID` those that reach someone. */
export function PolicyList({ organizationId }: { organizationId: string }) {
  const who = useSearchParams().get("who");
  const query = useAccessPolicies(who ? { who } : { organization: organizationId });
  const policies = useMemo(() => query.data ?? [], [query.data]);
  const [effect, setEffect] = useState("");
  const [place, setPlace] = useState("");
  const [show, setShow] = useState<Show>("active");

  const places = useMemo(() => {
    const found = new Map(
      policies.flatMap((policy) => policy.where).map((item) => [item.id, item])
    );
    return [...found.values()].sort((a, b) => pathOf(a).localeCompare(pathOf(b)));
  }, [policies]);
  const filtered = useMemo(
    () =>
      policies.filter(
        (policy) =>
          (!effect || policy.effect === effect) &&
          (!place || policy.where.some(({ id }) => id === place)) &&
          (show === "all" ||
            (policy.ended === (show === "ended") && (show !== "unused" || isUnused(policy))))
      ),
    [effect, place, policies, show]
  );
  const { controls, pageItems } = useResourceList(filtered, searchText);
  const ended = policies.filter((policy) => policy.ended).length;
  const unused = policies.filter((policy) => !policy.ended && isUnused(policy)).length;
  const someone = who && namedIn(policies, who);

  return (
    <>
      <PageActions>
        <Button asChild>
          <Link href={`/access/policies/new${who ? `?who=${who}` : ""}`}>
            <Plus /> Create Policy
          </Link>
        </Button>
      </PageActions>
      <Card>
        <CardContent>
          <QueryErrorNotice
            resource="policies"
            error={query.error}
            hasData={query.data !== undefined}
            onRetry={() => void query.refetch()}
          />
          {who && (
            <div className="mb-4 flex flex-wrap items-center gap-3 text-sm">
              <span>
                Policies that reach <strong>{someone ?? "them"}</strong>, also through groups.
              </span>
              <ShowAll />
            </div>
          )}
          <div className="mb-3 flex flex-wrap gap-3">
            <NativeSelect
              aria-label="Effect"
              className="w-auto"
              value={effect}
              onChange={(event) => setEffect(event.target.value)}
            >
              <option value="">Allows and blocks</option>
              <option value="allow">Allows</option>
              <option value="block">Blocks</option>
            </NativeSelect>
            <NativeSelect
              aria-label="Where"
              className="w-auto max-w-64"
              value={place}
              onChange={(event) => setPlace(event.target.value)}
            >
              <option value="">Anywhere</option>
              {places.map((item) => (
                <option key={item.id} value={item.id}>
                  {typeLabel(item.type)}: {pathOf(item)}
                </option>
              ))}
            </NativeSelect>
            <NativeSelect
              aria-label="Show"
              className="w-auto"
              value={show}
              onChange={(event) => setShow(event.target.value as Show)}
            >
              <option value="active">Active</option>
              <option value="unused">
                Not used in {DAYS_UNTIL_UNUSED} days ({unused})
              </option>
              <option value="ended">Ended ({ended})</option>
              <option value="all">Active and ended</option>
            </NativeSelect>
          </div>
          <ResourceListControls label="policies" {...controls} />
          <PolicyTable
            policies={pageItems}
            isLoading={query.isLoading}
            emptyMessage={
              policies.length > 0
                ? "No policy matches."
                : "You can see no policies here. People get access when a policy names them."
            }
          />
        </CardContent>
      </Card>
    </>
  );
}

/** The name behind `type/ID`, as far as a policy in the list says it. */
function namedIn(policies: AccessPolicy[], reference: string): string | undefined {
  const id = reference.split("/")[1]?.toLowerCase();
  return policies
    .flatMap((policy) => [...policy.who, ...policy.except])
    .find((item) => item.id.toLowerCase() === id)?.name;
}
