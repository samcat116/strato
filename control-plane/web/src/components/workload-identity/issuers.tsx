"use client";

import type { ReactNode } from "react";
import Link from "next/link";
import { CopyButton } from "@/components/ui/copy-button";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { Skeleton } from "@/components/ui/skeleton";
import { formatRelative } from "@/lib/format-time";
import {
  useCertificateIssuer,
  useWorkloadIdentity,
  useWorkloadIdentityHosts,
} from "@/lib/hooks/use-workload-identity";
import { cn } from "@/lib/utils";
import type {
  WorkloadIdentityHost,
  WorkloadIdentityIssuer,
  WorkloadIdentityOverview,
} from "@/types/api";
import { EntriesTable } from "./entries-table";
import { hostNote } from "./identity";

/**
 * Who vouches for the machines. SPIRE and the hosts belong to the installation,
 * so only system administrators see those.
 */
export function Issuers({
  organizationId,
  organizationName,
  isSystemAdmin,
}: {
  organizationId: string;
  organizationName: string;
  isSystemAdmin: boolean;
}) {
  const overview = useWorkloadIdentity(isSystemAdmin);
  const issuer = useCertificateIssuer(organizationId);
  const hosts = useWorkloadIdentityHosts(isSystemAdmin);

  return (
    <div className="space-y-8">
      <QueryErrorNotice
        resource="SPIRE's state"
        error={overview.error}
        hasData={!!overview.data}
        onRetry={() => void overview.refetch()}
      />
      <QueryErrorNotice
        resource="certificate issuer"
        error={issuer.error}
        hasData={!!issuer.data}
        onRetry={() => void issuer.refetch()}
      />
      <div className="grid gap-6 md:grid-cols-2">
        {overview.data && <SpireIssuer overview={overview.data} />}
        {issuer.data && (
          <CertificateIssuer
            issuer={issuer.data}
            organizationName={organizationName}
            isSystemAdmin={isSystemAdmin}
          />
        )}
        {(overview.isLoading || issuer.isLoading) && (
          <Skeleton className="h-44 w-full bg-muted" />
        )}
      </div>

      <QueryErrorNotice
        resource="hosts"
        error={hosts.error}
        hasData={!!hosts.data}
        onRetry={() => void hosts.refetch()}
      />
      {hosts.data && hosts.data.length > 0 && <Hosts hosts={hosts.data} />}

      {!!overview.data?.entries.length && (
        <details className="text-sm">
          <summary className="cursor-pointer font-semibold text-foreground">
            SPIRE registration entries ({overview.data.entries.length})
          </summary>
          <div className="mt-3">
            <EntriesTable entries={overview.data.entries} />
          </div>
        </details>
      )}
    </div>
  );
}

type Tone = "success" | "warning" | "muted";

function Issuer({
  title,
  status,
  tone,
  trustDomain,
  purpose,
  facts,
  warning,
}: {
  title: string;
  status: string;
  tone: Tone;
  trustDomain?: string | null;
  purpose: string;
  facts: ReactNode[];
  warning?: ReactNode;
}) {
  return (
    <section className="rounded-lg border-2 border-foreground p-5 text-sm">
      <div className="flex justify-between gap-3">
        <h2 className="min-w-0 font-semibold text-foreground">{title}</h2>
        <span
          className={cn(
            "flex shrink-0 items-center gap-1.5",
            tone === "success" && "text-success",
            tone === "warning" && "text-warning",
            tone === "muted" && "text-muted-foreground"
          )}
        >
          <span aria-hidden="true" className="size-2 rounded-full bg-current" />
          {status}
        </span>
      </div>
      {trustDomain && (
        <code className="mt-2 block text-xs break-all">{trustDomain}</code>
      )}
      <p className="mt-3 text-muted-foreground">{purpose}</p>
      {facts.length > 0 && (
        <ul className="mt-3 flex flex-wrap items-center gap-x-6 gap-y-1">
          {facts.map((fact, index) => (
            <li key={index}>{fact}</li>
          ))}
        </ul>
      )}
      {warning && <p className="mt-3 text-warning">{warning}</p>}
    </section>
  );
}

function SpireIssuer({ overview }: { overview: WorkloadIdentityOverview }) {
  const purpose = "SPIRE signs for hosts and for tokens to the Strato API";
  if (!overview.enabled) {
    return (
      <Issuer
        title="Strato's own names"
        status="Not set up"
        tone="muted"
        purpose={purpose}
        facts={[]}
        warning={
          <>
            Set <code>SPIRE_ENABLED=true</code> and{" "}
            <code>SPIRE_SERVER_API_ADDRESS</code> on the control plane.
          </>
        }
      />
    );
  }
  const nodes = overview.nodeAttestation.reduce((sum, group) => sum + group.count, 0);
  const banned = overview.nodeAttestation.reduce((sum, group) => sum + group.banned, 0);
  const { trustBundle, federation, issuance } = overview;
  const facts = [
    `${nodes} ${nodes === 1 ? "machine" : "machines"} trusted${banned ? `, ${banned} banned` : ""}`,
    trustBundle ? `Trust bundle read ${formatRelative(trustBundle.refreshedAt)}` : "No trust bundle yet",
  ];
  if (issuance.available) {
    const issued = (issuance.x509SVIDs ?? 0) + (issuance.jwtSVIDs ?? 0);
    facts.push(`${issued.toLocaleString()} issued in ${issuance.windowHours} h`);
  }
  if (federation.domains.length > 0) {
    facts.push(
      `Also trusts ${federation.domains
        .map(({ trustDomain, state }) =>
          state === "refresh_failed" ? `${trustDomain} (refresh failed)` : trustDomain
        )
        .join(", ")}`
    );
  }
  return (
    <Issuer
      title="Strato's own names"
      status={overview.warning ? "Needs a look" : "Working"}
      tone={overview.warning ? "warning" : "success"}
      trustDomain={overview.trustDomain}
      purpose={purpose}
      facts={facts}
      warning={overview.warning}
    />
  );
}

function CertificateIssuer({
  issuer,
  organizationName,
  isSystemAdmin,
}: {
  issuer: WorkloadIdentityIssuer;
  organizationName: string;
  isSystemAdmin: boolean;
}) {
  // Whether the key service answers is only known when it signs something, so
  // this doesn't claim more than that there is one.
  const [status, tone]: [string, Tone] = !issuer.available
    ? ["No key service", issuer.guests > 0 ? "warning" : "muted"]
    : issuer.trustDomain
      ? ["Set up", "success"]
      : ["Not used yet", "muted"];
  const facts: ReactNode[] = [
    `${issuer.guests} ${issuer.guests === 1 ? "guest" : "guests"} with certificates`,
  ];
  if (issuer.bundlePem) {
    facts.push(
      <span className="flex items-center gap-1">
        Root certificate
        <CopyButton
          value={issuer.bundlePem}
          label="Copy root certificate"
          toastMessage="Root certificate copied"
          className="-my-2"
        />
      </span>
    );
  }
  return (
    <Issuer
      title={`${organizationName}'s certificates`}
      status={status}
      tone={tone}
      trustDomain={issuer.trustDomain}
      purpose="The key service signs for mTLS between your guests and with your other services"
      facts={facts}
      warning={
        issuer.available ? undefined : isSystemAdmin ? (
          <>
            Set <code>KEY_SERVICE_ADDRESS</code> and <code>KEY_SERVICE_SECRET</code>{" "}
            on the control plane.
          </>
        ) : (
          "A system administrator has to set up a key service first."
        )
      }
    />
  );
}

const squares = {
  certificate: "border-foreground/80 bg-foreground/80",
  attention: "border-warning bg-warning",
  name: "border-foreground/30",
};

const Square = ({ kind }: { kind: keyof typeof squares }) => (
  <span aria-hidden="true" className={cn("size-4 border", squares[kind])} />
);

/** Past this many a row of squares says no more than the number does. */
const MAX_SQUARES = 120;

function Hosts({ hosts }: { hosts: WorkloadIdentityHost[] }) {
  return (
    <section>
      <div className="flex flex-wrap items-center justify-between gap-3 border-b border-foreground pb-2 text-sm">
        <h2 className="font-semibold text-foreground">Hosts and their guests</h2>
        <ul className="flex flex-wrap gap-4 text-xs text-muted-foreground">
          <li className="flex items-center gap-1.5">
            <Square kind="certificate" />
            Certificate on
          </li>
          <li className="flex items-center gap-1.5">
            <Square kind="attention" />
            Needs a look
          </li>
          <li className="flex items-center gap-1.5">
            <Square kind="name" />
            Name only
          </li>
        </ul>
      </div>
      <ul>
        {hosts.map((host) => (
          <HostRow key={host.id} host={host} />
        ))}
      </ul>
    </section>
  );
}

function HostRow({ host }: { host: WorkloadIdentityHost }) {
  const note = hostNote(host);
  const attention = Math.min(
    host.status === "online" ? (host.health?.needingAttention ?? 0) : 0,
    host.certificates
  );
  // Trouble first, so that a host with many guests doesn't cut it off.
  const kinds = Array.from(
    { length: Math.min(host.guests, MAX_SQUARES) },
    (_, index): keyof typeof squares =>
      index < attention ? "attention" : index < host.certificates ? "certificate" : "name"
  );
  return (
    <li className="grid items-center gap-x-4 gap-y-2 border-b border-border py-4 text-sm sm:grid-cols-[140px_minmax(0,1fr)_260px]">
      <Link href={`/agents/${host.id}`} className="truncate font-medium hover:text-info">
        {host.name}
      </Link>
      <span className="flex flex-wrap items-center gap-1">
        <span className="sr-only">
          {host.guests} guests, {host.certificates} with certificates on
        </span>
        {kinds.map((kind, index) => (
          <Square key={index} kind={kind} />
        ))}
        {host.guests > MAX_SQUARES && (
          <span aria-hidden="true" className="ml-1 text-xs text-muted-foreground">
            +{host.guests - MAX_SQUARES}
          </span>
        )}
        {host.guests === 0 && <span className="text-muted-foreground">No guests</span>}
      </span>
      <span className={note.warning ? "text-warning" : "text-muted-foreground"}>
        {note.text}
      </span>
    </li>
  );
}
