import type { Agent, HostSetupChange } from "@/types/api";
import { DetailRow, DetailRows, PageSection } from "./detail-rows";

/** Whether setting the host up again would change something. */
export function isHostSetupBehind(agent: Agent): boolean {
  return (agent.hostSetup?.changes.length ?? 0) > 0;
}

function Change({ change }: { change: HostSetupChange }) {
  return (
    <li>
      {change.summary}
      {change.interrupts && (
        <p className="text-xs/5 text-muted-foreground">{change.interrupts}</p>
      )}
    </li>
  );
}

/** What setting the host up again would change. */
export function AgentHostSetup({ agent }: { agent: Agent }) {
  const setup = agent.hostSetup;
  if (!setup) return null;

  const count = setup.changes.length;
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
      </DetailRows>
    </PageSection>
  );
}
