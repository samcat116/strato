"use client";

import type { ReactNode } from "react";
import { AlertTriangle } from "lucide-react";
import { Badge } from "@/components/ui/badge";
import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import type { IAMWhoCanResponse } from "@/lib/api/platform-services";
import { formatDateTime } from "@/lib/format-time";
import {
  useBindableRoles,
  useGroups,
  useHierarchy,
  usePeople,
} from "@/lib/hooks";
import { useServiceAccounts } from "@/lib/hooks/use-project-integrations";
import { useWorkloadRegistrations } from "@/lib/hooks/use-workload-registrations";
import { useAuth, useOrganization, useProjectContext } from "@/providers";
import type { IAMNode } from "@/types/api";
import { hierarchyOptions, nodeTypeLabel } from "./iam-nodes";

type Entry = IAMWhoCanResponse["principals"][number];
type PrincipalType = "user" | "group" | "service_account" | "workload";

const sameId = (left: string | undefined, right: string | undefined) =>
  left?.toLowerCase() === right?.toLowerCase();

function Notice({ children }: { children: ReactNode }) {
  return (
    <div className="flex items-start gap-2 rounded-md border border-warning/40 bg-warning/10 p-3 text-sm">
      <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-warning" />
      <div>{children}</div>
    </div>
  );
}

function EntryStatus({
  entry,
  ceilingNames,
}: {
  entry: Entry;
  ceilingNames: string;
}) {
  // Nothing checks a group against the limits: only its members act, and each
  // of them has a row of their own that says whether they can.
  const isGroup = entry.principal.type === "group";
  return (
    <div className="flex flex-wrap gap-1">
      {isGroup && (
        <Badge
          variant="outline"
          title="Each member's own row shows whether they can act"
        >
          Grant to members
        </Badge>
      )}
      {entry.ceilinged && (
        <Badge
          variant="outline"
          className="border-destructive/30 bg-destructive/10 text-destructive"
        >
          Blocked{ceilingNames && ` by ${ceilingNames}`}
        </Badge>
      )}
      {entry.principalDisabled && (
        <Badge
          variant="outline"
          className="border-warning/30 bg-warning/10 text-warning"
        >
          Account disabled
        </Badge>
      )}
      {entry.principalExternalToOrg && (
        <Badge variant="outline">Outside the organization</Badge>
      )}
      {!isGroup && !entry.ceilinged && !entry.principalDisabled && (
        <Badge
          variant="outline"
          className="border-success/30 bg-success/10 text-success"
        >
          Has access
        </Badge>
      )}
    </div>
  );
}

/**
 * A who-can answer as a list of people and groups. The API answers in ids, so
 * the names come from the lists an administrator can read; whatever isn't in
 * them, such as a group of another organization, is shown by its id.
 */
export function WhoCanResults({
  answer,
  nodeName,
}: {
  answer: IAMWhoCanResponse;
  nodeName?: string;
}) {
  const { user } = useAuth();
  const { currentOrg } = useOrganization();
  const { currentProject } = useProjectContext();
  const { data: users = [] } = usePeople(currentOrg?.id);
  const { data: groups = [] } = useGroups(currentOrg?.id ?? "");
  const { data: accounts = [] } = useServiceAccounts(currentProject?.id ?? "");
  const { data: workloads = [] } = useWorkloadRegistrations(!!user?.isSystemAdmin);
  const { data: hierarchy } = useHierarchy(currentOrg?.id);
  const { data: roles = [] } = useBindableRoles(
    answer.node.type,
    answer.node.id
  );
  const known = hierarchy
    ? Object.values(hierarchyOptions(hierarchy.organization)).flat()
    : [];

  const nodeLabel = (node: IAMNode) => {
    const name =
      known.find(({ id }) => sameId(id, node.id))?.name ??
      (sameId(node.id, answer.node.id) ? nodeName : undefined) ??
      node.id;
    return `${nodeTypeLabel(node.type)} ${name}`;
  };
  const describePrincipal = ({
    type,
    id,
  }: Entry["principal"]): { name: string; detail: string } => {
    // The API also answers with machine identities, which its schema leaves out.
    switch (type as PrincipalType) {
      case "user": {
        const user = users.find((candidate) => sameId(candidate.id, id));
        return user
          ? { name: user.displayName || user.username, detail: user.email }
          : { name: id, detail: "User" };
      }
      case "group": {
        const group = groups.find((candidate) => sameId(candidate.id, id));
        return { name: group?.name ?? id, detail: "Group" };
      }
      case "service_account": {
        const account = accounts.find((candidate) => sameId(candidate.id, id));
        return { name: account?.name ?? id, detail: "Service account" };
      }
      case "workload": {
        const workload = workloads.find((candidate) =>
          sameId(candidate.id, id)
        );
        return {
          name: workload?.displayName ?? workload?.spiffeId ?? id,
          detail: "Workload",
        };
      }
      default:
        return { name: id, detail: type };
    }
  };
  const accessLabel = (entry: Entry) => {
    if (entry.source === "systemAdmin") return "System administrator";
    if (entry.source === "orgMembership") return "Organization membership";
    const role = roles.find(({ id }) => sameId(id, entry.role))?.name;
    return role ? `${role} role` : `Role ${entry.role ?? "unknown"}`;
  };
  const ceilingNames = (entry: Entry) =>
    (entry.ceilingPolicyIDs ?? [])
      .map(
        (policyId) =>
          answer.ceilings.find(({ kind, id }) =>
            sameId(`${kind}-${id}`, policyId)
          )?.name ?? policyId
      )
      .join(", ");

  return (
    <div className="space-y-4">
      <p className="text-sm text-foreground">
        Who can <span className="font-mono">{answer.action}</span> on{" "}
        <span className="font-medium">{nodeLabel(answer.node)}</span>
      </p>

      {answer.openToAllAuthenticatedUsers && (
        <Notice>
          Every signed-in user can do this here, not only the ones listed.
        </Notice>
      )}
      {answer.authoredPolicies.length > 0 && (
        <Notice>
          These custom policies may also allow it
          {answer.authoredPolicyCaveat &&
            ", for people this list can't include"}
          :{" "}
          {answer.authoredPolicies
            .map(
              (policy) =>
                `${policy.name} (${nodeLabel(policy.owner)}${
                  policy.actionMatch === "unknown" ? ", unclear match" : ""
                })`
            )
            .join(", ")}
          .
        </Notice>
      )}

      <ResourceTable
        columns={["Who", "Access", "Granted On", "Expires", "Status"]}
        hasActions={false}
        isEmpty={answer.principals.length === 0}
        emptyMessage="No one is granted this."
      >
        {answer.principals.map((entry, index) => {
          const { name, detail } = describePrincipal(entry.principal);
          return (
            // One person can hold the same access twice, so the row's position is
            // the only thing that tells two grants apart.
            <TableRow key={index}>
              <TableCell>
                <div className="font-medium">{name}</div>
                <div className="text-xs text-muted-foreground">{detail}</div>
              </TableCell>
              <TableCell>
                <div className="text-foreground/80 first-letter:uppercase">
                  {accessLabel(entry)}
                </div>
                {entry.via && (
                  <div className="text-xs text-muted-foreground">
                    Through group {describePrincipal(entry.via).name}
                  </div>
                )}
              </TableCell>
              <TableCell className="text-foreground/80">
                {entry.grantedOn ? nodeLabel(entry.grantedOn) : "—"}
              </TableCell>
              <TableCell className="text-muted-foreground">
                {entry.expiresAt ? formatDateTime(entry.expiresAt) : "Never"}
              </TableCell>
              <TableCell className="whitespace-normal">
                <EntryStatus entry={entry} ceilingNames={ceilingNames(entry)} />
              </TableCell>
            </TableRow>
          );
        })}
      </ResourceTable>

      {answer.ceilings.length > 0 && (
        <p className="text-sm text-muted-foreground">
          Limits in force here:{" "}
          {answer.ceilings
            .map(
              (ceiling) =>
                `${ceiling.name} (${ceiling.kind} on ${nodeLabel(ceiling.node)})`
            )
            .join(", ")}
          .
        </p>
      )}
    </div>
  );
}
