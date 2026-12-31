import { useState } from "react";
import { formatDateTime } from "@/lib/format-time";
import type { Agent, HostSetupChange, HostSetupPastChange } from "@/types/api";
import { CopyButton } from "@/components/ui/copy-button";
import { Badge } from "@/components/ui/badge";
import { DetailRow, DetailRows, PageSection } from "./detail-rows";

/** What an operator runs on the host. It shows the changes and asks first. */
const command = "sudo strato-agent host setup";

/** Whether setting the host up again would change something. */
export function isHostSetupBehind(agent: Agent): boolean {
  return (agent.hostSetup?.changes.length ?? 0) > 0;
}

/** Whether a security update waits for somebody to install it on the host. */
export function hasSecurityUpdate(agent: Agent): boolean {
  return agent.hostSetup?.changes.some((change) => change.fixesSecurity) ?? false;
}

/** Ubuntu looks every day. After this long, something keeps it from that. */
const staleAfterDays = 7;

function PackagesCheckedAt({ at }: { at: string }) {
  const [now] = useState(Date.now);
  const isStale = now - Date.parse(at) > staleAfterDays * 24 * 60 * 60 * 1000;
  return (
    <>
      {formatDateTime(at)}
      {isStale && (
        <p className="text-xs/5 text-warning">
          Newer security updates may be missing here. To look for them now, run{" "}
          <code className="font-mono">sudo apt-get update</code> on the host.
        </p>
      )}
    </>
  );
}

function Change({ change }: { change: HostSetupChange }) {
  return (
    <li>
      {change.summary}
      {change.fixesSecurity && (
        <Badge variant="outline" className="ml-2 border-warning/40 text-warning">
          Security
        </Badge>
      )}
      {change.interrupts && (
        <p className="text-xs/5 text-muted-foreground">{change.interrupts}</p>
      )}
      {change.conflict && (
        <p className="text-xs/5 text-warning">{change.conflict}</p>
      )}
    </li>
  );
}

function PastChange({ change }: { change: HostSetupPastChange }) {
  return (
    <li>
      {change.summary}
      <p className="text-xs/5 text-muted-foreground">
        {formatDateTime(change.at)} with {change.version},{" "}
        {change.automatic ? "by Strato" : "by an operator"}
      </p>
    </li>
  );
}

/** What setting the host up again would change, and what was changed last. */
export function AgentHostSetup({ agent }: { agent: Agent }) {
  const setup = agent.hostSetup;
  if (!setup) return null;

  const count = setup.changes.length;
  const isBehind = setup.mode === "managed" && count > 0;
  // Strato makes what nobody notices itself, where automatic updates are on.
  const needsOperator =
    !agent.autoUpdate ||
    !setup.makesChanges ||
    setup.changes.some((change) => change.needsOperator || change.conflict);
  const state = setup.problem
    ? "Unknown"
    : setup.mode !== "managed"
      ? "Managed by another tool"
      : count === 0
        ? "Up to date"
        : `Behind by ${count} ${count === 1 ? "change" : "changes"}`;

  return (
    <PageSection
      title="Host setup"
      info="Compares this host with one that Strato's installer would set up today. A host that is behind keeps working."
    >
      <DetailRows>
        <DetailRow label="Status">
          {state}
          {setup.problem && (
            <p className="text-xs/5 text-warning">{setup.problem}</p>
          )}
        </DetailRow>
        {setup.mode === "managed" && (
          <DetailRow label="Last set up with">
            {setup.appliedVersion ?? "Not recorded"}
          </DetailRow>
        )}
        <DetailRow label="Would change">
          {count > 0 && (
            <ul className="space-y-2">
              {setup.changes.map((change) => (
                <Change key={change.id} change={change} />
              ))}
            </ul>
          )}
        </DetailRow>
        <DetailRow label="Looked for package updates">
          {setup.packagesCheckedAt && <PackagesCheckedAt at={setup.packagesCheckedAt} />}
        </DetailRow>
        <DetailRow label="On the host, run">
          {isBehind && needsOperator && (
            <span className="flex items-center gap-1">
              <code className="font-mono text-xs">{command}</code>
              <CopyButton value={command} label="Copy command" />
            </span>
          )}
        </DetailRow>
        <DetailRow label="Next">
          {isBehind &&
            !needsOperator &&
            "Strato makes these changes by itself, one host at a time."}
        </DetailRow>
        <DetailRow label="Last changes">
          {setup.recentChanges.length > 0 && (
            <ul className="space-y-2">
              {setup.recentChanges
                .slice(-5)
                .reverse()
                .map((change) => (
                  <PastChange key={`${change.id} ${change.at}`} change={change} />
                ))}
            </ul>
          )}
        </DetailRow>
      </DetailRows>
    </PageSection>
  );
}
