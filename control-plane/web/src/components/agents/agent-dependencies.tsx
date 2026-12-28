import { formatRelative } from "@/lib/format-time";
import { cn } from "@/lib/utils";
import type { Agent, NodeDependencyObservation } from "@/types/api";
import {
  DEPENDENCY_NAMES,
  dependencyState,
  STATE_LABELS,
  type DependencyState,
} from "./dependencies";
import { DetailRow, DetailRows, PageSection } from "./detail-rows";

const ORDER = Object.keys(DEPENDENCY_NAMES);

const STATE_COLORS: Partial<Record<DependencyState, string>> = {
  attention: "text-warning",
  failed: "text-destructive",
  checking: "text-muted-foreground",
  "not-installed": "text-muted-foreground",
};

function version({ installedVersion, daemonVersion }: NodeDependencyObservation) {
  if (!daemonVersion || daemonVersion === installedVersion) {
    return installedVersion ?? undefined;
  }
  return installedVersion
    ? `${daemonVersion} running, ${installedVersion} installed`
    : daemonVersion;
}

function Dependency({ observation }: { observation: NodeDependencyObservation }) {
  const state = dependencyState(observation);
  const number = version(observation);
  return (
    <>
      <span className="flex flex-wrap gap-x-3">
        {number}
        {(state !== "working" || !number) && (
          <span className={STATE_COLORS[state]}>{STATE_LABELS[state]}</span>
        )}
      </span>
      {observation.reason && state !== "not-installed" && (
        <p
          className={cn(
            "text-xs/5",
            state === "working" ? "text-warning" : "text-muted-foreground",
          )}
        >
          {observation.reason.message}
        </p>
      )}
    </>
  );
}

/** The software and other things on the host that the agent relies on. */
export function AgentDependencies({ agent }: { agent: Agent }) {
  const observations = [...agent.dependencyObservations].sort(
    (a, b) => ORDER.indexOf(a.id) - ORDER.indexOf(b.id),
  );
  if (observations.length === 0) return null;

  const isUnneeded = (observation: NodeDependencyObservation) =>
    dependencyState(observation) === "not-needed";
  const unneeded = observations.filter(isUnneeded);
  const reportedAt = agent.dependencyObservationsReceivedAt;

  return (
    <PageSection title="Dependencies">
      {!agent.isOnline && reportedAt && (
        <p className="mb-3 text-sm text-muted-foreground">
          Last reported {formatRelative(reportedAt)}
        </p>
      )}
      <DetailRows>
        {observations
          .filter((observation) => !isUnneeded(observation))
          .map((observation) => (
            <DetailRow
              key={observation.id}
              label={DEPENDENCY_NAMES[observation.id] ?? observation.id}
            >
              <Dependency observation={observation} />
            </DetailRow>
          ))}
        <DetailRow label="Not needed here">
          {unneeded
            .map(({ id }) => DEPENDENCY_NAMES[id] ?? id)
            .join(", ")}
        </DetailRow>
      </DetailRows>
    </PageSection>
  );
}
