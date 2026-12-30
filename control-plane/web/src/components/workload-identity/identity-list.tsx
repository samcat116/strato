"use client";

import { useEffect, useState } from "react";
import Link from "next/link";
import { Search } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { Skeleton } from "@/components/ui/skeleton";
import { useProjectsForOrganization } from "@/lib/hooks/use-projects";
import {
  useWorkloadIdentities,
  useWorkloadIdentityById,
} from "@/lib/hooks/use-workload-identity";
import { cn } from "@/lib/utils";
import type { WorkloadIdentity, WorkloadIdentityKind } from "@/types/api";
import { IdentityDetail } from "./identity-detail";
import {
  identityPlace,
  identityProblem,
  kindIcons,
  policyText,
  roleText,
} from "./identity";

const sections: { group: WorkloadIdentity["group"]; title: string }[] = [
  { group: "access", title: "Has access to Strato" },
  { group: "certificate", title: "Only has a certificate" },
  { group: "unused", title: "No access yet" },
  { group: "idle", title: "No access and no certificate" },
];

const kinds: { value: WorkloadIdentityKind; label: string }[] = [
  { value: "service_account", label: "Service accounts" },
  { value: "vm", label: "VMs" },
  { value: "sandbox", label: "Sandboxes" },
  { value: "workload", label: "Registered directly" },
];

/** The columns of the headings and of every row. */
const COLUMNS =
  "grid grid-cols-[20px_minmax(0,1fr)_minmax(0,1fr)] items-center gap-3 px-2 sm:grid-cols-[20px_minmax(0,1fr)_minmax(0,1fr)_80px]";

/** The value once it has stopped changing for a moment. */
function useSettled(value: string, delay = 250): string {
  const [settled, setSettled] = useState(value);
  useEffect(() => {
    const timer = setTimeout(() => setSettled(value), delay);
    return () => clearTimeout(timer);
  }, [value, delay]);
  return settled;
}

/** The time, for telling whether what a host last said is still recent. */
function useNow(): number {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    const timer = setInterval(() => setNow(Date.now()), 10_000);
    return () => clearInterval(timer);
  }, []);
  return now;
}

export function IdentityList({
  organizationId,
  pickedId,
  onPick,
}: {
  organizationId: string;
  /** The identity someone opened. Without one, the first is shown beside the list. */
  pickedId: string | undefined;
  onPick: (id: string | undefined) => void;
}) {
  const [query, setQuery] = useState("");
  const [kind, setKind] = useState<WorkloadIdentityKind | "">("");
  const [projectId, setProjectId] = useState("");
  const [showIdle, setShowIdle] = useState(false);
  const search = useSettled(query.trim());
  const now = useNow();

  const projects = useProjectsForOrganization(organizationId);
  const list = useWorkloadIdentities(organizationId, {
    search: search || undefined,
    kind: kind || undefined,
    projectId: projectId || undefined,
    // A search is for something in particular, so it looks everywhere.
    includeIdle: showIdle || !!search,
  });
  const identities = list.data?.pages.flatMap((page) => page.items) ?? [];
  const counts = list.data?.pages[0]?.counts;
  const openPolicies = list.data?.pages[0]?.openPolicies ?? [];
  const filtered = !!(search || kind || projectId);

  const listed = pickedId
    ? identities.find((identity) => identity.id === pickedId)
    : identities[0];
  const alone = useWorkloadIdentityById(
    organizationId,
    pickedId && !listed ? pickedId : undefined
  );
  const shown = listed ?? (pickedId ? alone.data : undefined);

  return (
    <div className="grid gap-8 lg:grid-cols-[minmax(0,1fr)_320px]">
      <Card className={cn("min-w-0 self-start", pickedId && "max-lg:hidden")}>
        <CardContent>
          <div className="mb-5 flex flex-col gap-2 sm:flex-row">
            <div className="relative flex-1">
              <Search
                aria-hidden="true"
                className="absolute left-3 top-2.5 size-4 text-muted-foreground"
              />
              <Input
                type="search"
                aria-label="Search identities"
                placeholder="Search by name or SPIFFE ID…"
                value={query}
                onChange={(event) => setQuery(event.target.value)}
                className="pl-9"
              />
            </div>
            <div className="flex gap-2">
              <NativeSelect
                aria-label="Kind"
                className="sm:w-40"
                value={kind}
                onChange={(event) =>
                  setKind(event.target.value as WorkloadIdentityKind | "")
                }
              >
                <option value="">Every kind</option>
                {kinds.map(({ value, label }) => (
                  <option key={value} value={value}>
                    {label}
                  </option>
                ))}
              </NativeSelect>
              <NativeSelect
                aria-label="Project"
                className="sm:w-40"
                value={projectId}
                onChange={(event) => setProjectId(event.target.value)}
              >
                <option value="">Every project</option>
                {projects.data?.map((project) => (
                  <option key={project.id} value={project.id}>
                    {project.name}
                  </option>
                ))}
              </NativeSelect>
            </div>
          </div>

          <QueryErrorNotice
            resource="workload identities"
            error={list.error}
            hasData={!!list.data}
            onRetry={() => void list.refetch()}
          />
          {openPolicies.length > 0 && (
            <p className="mb-5 text-sm text-muted-foreground">
              {openPolicies.length === 1 ? "A custom policy" : `${openPolicies.length} custom policies`}{" "}
              can give any of these more access than is shown here:{" "}
              <Link
                href="/access/custom-policies"
                className="text-foreground underline underline-offset-4"
              >
                {openPolicies.slice(0, 3).join(", ")}
                {openPolicies.length > 3 && ` and ${openPolicies.length - 3} more`}
              </Link>
            </p>
          )}
          {list.isLoading && <Skeleton className="h-64 w-full bg-muted" />}

          {identities.length > 0 && (
            <div
              aria-hidden="true"
              className={cn(COLUMNS, "h-10 border-b bg-background text-sm font-medium text-muted-foreground")}
            >
              <span className="col-span-2">Name</span>
              <span>Access</span>
              <span className="hidden sm:block">Certificate</span>
            </div>
          )}
          {sections.map(({ group, title }) => {
            const rows = identities.filter((identity) => identity.group === group);
            if (rows.length === 0) return null;
            return (
              <section key={group}>
                <h2 className="flex justify-between border-b bg-muted/50 px-2 py-1.5 text-xs font-medium text-muted-foreground">
                  {title}
                  <span>
                    {counts?.[group]}
                  </span>
                </h2>
                <ul>
                  {rows.map((identity) => (
                    <li key={identity.id} className="border-b">
                      <IdentityRow
                        identity={identity}
                        problem={identityProblem(identity, now)}
                        isShown={identity.id === shown?.id}
                        onPick={() => onPick(identity.id)}
                      />
                    </li>
                  ))}
                </ul>
              </section>
            );
          })}

          {list.hasNextPage && (
            <Button
              variant="outline"
              className="mt-4"
              disabled={list.isFetchingNextPage}
              onClick={() => void list.fetchNextPage()}
            >
              Show More
            </Button>
          )}
          {list.data && identities.length === 0 && (filtered || !counts?.idle) && (
            <p className="py-6 text-sm text-muted-foreground">
              {filtered && !counts?.idle
                ? "No identity matches."
                : filtered
                  ? "None with access or a certificate."
                  : "No identities yet. Every VM and sandbox gets one when it is created."}
            </p>
          )}
          {!search && !!counts?.idle && (
            <p className="mt-4 text-sm text-muted-foreground">
              {showIdle
                ? "VMs and sandboxes without access or a certificate are listed too."
                : idleText(counts.idle, identities.length > 0)}{" "}
              <button
                type="button"
                className="cursor-pointer text-foreground underline underline-offset-4"
                onClick={() => setShowIdle(!showIdle)}
              >
                {showIdle ? "Hide them" : counts.idle === 1 ? "Show it" : "Show them"}
              </button>
            </p>
          )}
        </CardContent>
      </Card>

      <aside
        aria-label="Identity details"
        className={cn(
          "min-w-0",
          !pickedId && "max-lg:hidden"
        )}
      >
        {shown ? (
          <IdentityDetail
            key={shown.id}
            organizationId={organizationId}
            identity={shown}
            problem={identityProblem(shown, now)}
            onClose={() => onPick(undefined)}
          />
        ) : pickedId && alone.isLoading ? (
          <Skeleton className="h-64 w-full bg-muted" />
        ) : pickedId ? (
          <div className="space-y-3 text-sm text-muted-foreground">
            <p>This identity is gone.</p>
            <Button variant="outline" onClick={() => onPick(undefined)}>
              Back to the List
            </Button>
          </div>
        ) : null}
      </aside>
    </div>
  );
}

function idleText(count: number, more: boolean): string {
  return count === 1
    ? `1${more ? " more" : ""} VM or sandbox has an identity but no access and no certificate.`
    : `${count}${more ? " more" : ""} VMs and sandboxes have an identity but no access and no certificate.`;
}

function IdentityRow({
  identity,
  problem,
  isShown,
  onPick,
}: {
  identity: WorkloadIdentity;
  problem: string | undefined;
  isShown: boolean;
  onPick: () => void;
}) {
  const Icon = kindIcons[identity.kind];
  return (
    <button
      type="button"
      onClick={onPick}
      aria-current={isShown || undefined}
      className={cn(
        COLUMNS,
        "w-full cursor-pointer py-2 text-left text-sm outline-none hover:bg-muted/60 focus-visible:ring-2 focus-visible:ring-ring",
        // On a phone the details take the place of the list.
        isShown && "lg:bg-muted"
      )}
    >
      <Icon
        aria-hidden="true"
        className={cn(
          "size-4 text-muted-foreground",
          isShown && "lg:text-info"
        )}
      />
      <span className="min-w-0">
        <span
          className={cn("block truncate font-medium", isShown && "lg:text-info")}
          title={identity.name}
        >
          {identity.name}
        </span>
        <span className="block truncate text-xs text-muted-foreground">
          {identityPlace(identity)}
        </span>
      </span>
      <span className="min-w-0">
        <RoleSummary identity={identity} />
        {problem && <span className="block text-xs text-warning">{problem}</span>}
      </span>
      <span className="hidden text-xs text-muted-foreground sm:block">
        <CertificateState identity={identity} />
      </span>
    </button>
  );
}

/** Only guests get a certificate from Strato. For the others it knows nothing about one. */
function CertificateState({ identity }: { identity: WorkloadIdentity }) {
  const isGuest = identity.kind === "vm" || identity.kind === "sandbox";
  if (!isGuest) return <span aria-hidden="true">—</span>;
  return (
    <>
      <span className="sr-only">Certificate </span>
      {identity.certificateSpiffeId ? "On" : "Off"}
    </>
  );
}

function RoleSummary({
  identity: { roles, policies },
}: {
  identity: WorkloadIdentity;
}) {
  const access = [...roles.map(roleText), ...policies.map(policyText)];
  if (access.length === 0) return <span className="text-muted-foreground">No access</span>;
  return (
    <span title={access.join("\n")}>
      {access.slice(0, 2).join(", ")}
      {access.length > 2 && ` and ${access.length - 2} more`}
    </span>
  );
}
