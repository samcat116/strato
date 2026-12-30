import Link from "next/link";
import { AlertTriangle, Loader2 } from "lucide-react";
import { CopyButton } from "@/components/ui/copy-button";
import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import { formatDateTime, formatRelative } from "@/lib/format-time";
import type { ReleaseHost } from "@/lib/api/release";
import type { HostSetupChange } from "@/types/api";
import { hostEffects, stoppedWorkloads } from "./host-effects";

/** What an operator runs on a host once it has the new version. */
const command = "sudo strato-agent host setup";

const unanswered: Partial<Record<ReleaseHost["state"], string>> = {
  current: "Runs this version already",
  unchecked: "Not checked yet",
  offline: "Offline, so it can't be checked",
  unsupported: "Its agent is too old to check this",
};

function Changes({
  label,
  changes,
}: {
  label: string;
  changes: HostSetupChange[];
}) {
  if (changes.length === 0) return null;
  return (
    <div>
      <p className="text-xs text-muted-foreground">{label}</p>
      <ul className="mt-0.5 space-y-1.5">
        {changes.map((change) => (
          <li key={change.id}>
            {change.summary}
            {change.interrupts && (
              <p className="text-xs/5 text-warning">{change.interrupts}</p>
            )}
            {change.conflict && (
              <p className="text-xs/5 text-warning">{change.conflict}</p>
            )}
          </li>
        ))}
      </ul>
    </div>
  );
}

function HostAnswer({ host }: { host: ReleaseHost }) {
  const text = unanswered[host.state];
  if (text) return <span className="text-muted-foreground">{text}</span>;
  if (host.state === "checking") {
    return (
      <span className="flex items-center gap-2 text-muted-foreground">
        <Loader2 className="h-4 w-4 animate-spin" />
        Checking
      </span>
    );
  }
  if (host.state === "failed") {
    return <p className="text-destructive">Check failed: {host.failure}</p>;
  }

  const { automatic, before, after, obstacles, isKnown } = hostEffects(host);
  const setup = host.hostSetup;
  return (
    <div className="space-y-3">
      {obstacles.length > 0 && (
        <div className="flex items-start gap-2 text-destructive">
          <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0" />
          <p>The update stops here: {obstacles.join("; ")}.</p>
        </div>
      )}
      <Changes label="You do this before the update" changes={before} />
      <Changes label="Strato does this" changes={automatic} />
      <Changes label="You do this after the update" changes={after} />
      {!isKnown ? (
        // An obstacle that names the problem says enough.
        !host.obstacles.some(({ stopsHostSetup }) => stopsHostSetup) && (
          <p className="text-muted-foreground">
            {setup?.problem ??
              "The new version didn't say what it changes here."}
          </p>
        )
      ) : (
        automatic.length + before.length + after.length === 0 && (
          <p>
            {setup?.mode === "managed"
              ? "Only the agent"
              : "Only the agent. Another tool manages this host."}
          </p>
        )
      )}
    </div>
  );
}

/** What an update changes on each host, and what stops there meanwhile. */
export function UpdateHosts({
  hosts,
  isLoading,
}: {
  hosts: ReleaseHost[];
  isLoading: boolean;
}) {
  const effects = hosts
    .filter((host) => host.state === "checked")
    .map(hostEffects);
  return (
    <div className="space-y-4">
      <ResourceTable
        columns={["Host", "What the update does"]}
        hasActions={false}
        isLoading={isLoading}
        isEmpty={hosts.length === 0}
        emptyMessage="No hosts yet."
      >
        {hosts.map((host) => {
          const stopped = stoppedWorkloads(host);
          return (
            <TableRow key={host.id}>
              <TableCell className="align-top">
                <Link
                  href={`/agents/${host.id}`}
                  className="font-medium text-foreground hover:text-info"
                >
                  {host.name}
                </Link>
                <p className="text-sm text-muted-foreground">{host.version}</p>
                {host.checkedAt && (
                  <p
                    className="text-xs text-muted-foreground"
                    title={formatDateTime(host.checkedAt)}
                  >
                    Checked {formatRelative(host.checkedAt)}
                  </p>
                )}
              </TableCell>
              <TableCell className="space-y-3 whitespace-normal align-top">
                {host.state !== "current" && stopped.length > 0 && (
                  <div>
                    <p className="text-xs text-muted-foreground">
                      When its agent restarts
                    </p>
                    {stopped.map((text) => (
                      <p key={text} className="text-warning">
                        {text}
                      </p>
                    ))}
                  </div>
                )}
                <HostAnswer host={host} />
              </TableCell>
            </TableRow>
          );
        })}
      </ResourceTable>
      {/* A change with a conflict says itself what to do. */}
      {effects.some(({ before }) => before.some(({ conflict }) => !conflict)) && (
        <p className="text-sm">
          For what comes before the update, download the new version&apos;s
          agent to the host and run its <code className="text-xs">host setup</code>.
          The installed one doesn&apos;t know these changes yet.
        </p>
      )}
      {effects.some(({ after }) => after.length > 0) && (
        <p className="flex flex-wrap items-center gap-1 text-sm">
          For what comes after the update, run this on the host:
          <code className="font-mono text-xs">{command}</code>
          <CopyButton value={command} label="Copy command" />
        </p>
      )}
    </div>
  );
}
