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
  useUsers,
} from "@/lib/hooks";
import { useOrganization } from "@/providers";
import type { IAMNode } from "@/types/api";
import { hierarchyOptions, nodeTypeLabel } from "./iam-nodes";

type Entry = IAMWhoCanResponse["principals"][number];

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
  const { currentOrg } = useOrganization();
  const { data: users = [] } = useUsers();
  const { data: groups = [] } = useGroups(currentOrg?.id ?? "");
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
  const principalName = ({ type, id }: Entry["principal"]) => {
    if (type === "group") {
      return groups.find((group) => sameId(group.id, id))?.name ?? id;
    }
    const user = users.find((candidate) => sameId(candidate.id, id));
    return user ? user.displayName || user.username : id;
  };
  const principalDetail = ({ type, id }: Entry["principal"]) =>
    type === "group"
      ? "Group"
      : (users.find((candidate) => sameId(candidate.id, id))?.email ?? "User");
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
        emptyMessage="No user or group is granted this."
      >
        {answer.principals.map((entry, index) => (
          // One person can hold the same access twice, so the row's position is
          // the only thing that tells two grants apart.
          <TableRow key={index}>
            <TableCell>
              <div className="font-medium">{principalName(entry.principal)}</div>
              <div className="text-xs text-muted-foreground">
                {principalDetail(entry.principal)}
              </div>
            </TableCell>
            <TableCell>
              <div className="text-foreground/80 first-letter:uppercase">
                {accessLabel(entry)}
              </div>
              {entry.via && (
                <div className="text-xs text-muted-foreground">
                  Through group {principalName(entry.via)}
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
              <div className="flex flex-wrap gap-1">
                {entry.ceilinged && (
                  <Badge
                    variant="outline"
                    className="border-destructive/30 bg-destructive/10 text-destructive"
                  >
                    Blocked
                    {ceilingNames(entry) && ` by ${ceilingNames(entry)}`}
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
                {!entry.ceilinged && !entry.principalDisabled && (
                  <Badge
                    variant="outline"
                    className="border-success/30 bg-success/10 text-success"
                  >
                    Has access
                  </Badge>
                )}
              </div>
            </TableCell>
          </TableRow>
        ))}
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
