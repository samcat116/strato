"use client";

import { useState } from "react";
import { Pencil, Trash2 } from "lucide-react";
import { toast } from "sonner";
import { Badge } from "@/components/ui/badge";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { ReplacedByPolicies } from "@/components/iam/older-rules";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { ApiError } from "@/lib/api/client";
import { errorMessage } from "@/lib/errors";
import {
  useDeleteGuardrail,
  useProjectGuardrails,
} from "@/lib/hooks/use-governance";
import { usePermissions } from "@/lib/hooks/use-permissions";
import { useAuth } from "@/providers";
import { confirmAction } from "@/providers/confirmation-provider";
import { EditGuardrailDialog } from "./edit-guardrail-dialog";
import type { Guardrail } from "./guardrail-match-fields";
import { nodeTypeLabel } from "./iam-nodes";

const SHAPE_LABELS: Record<string, string> = {
  unconditional: "Everyone",
  principal: "Certain principals",
  resource: "Certain resources",
  "principal+resource": "Certain principals and resources",
};

export function GuardrailsSection({
  projectId,
  projectName,
}: {
  projectId: string;
  projectName: string;
}) {
  const [editing, setEditing] = useState<Guardrail | null>(null);
  const query = useProjectGuardrails(projectId);
  const remove = useDeleteGuardrail();
  const { user } = useAuth();
  const { places = [], guardrails = [] } = query.data ?? {};
  const { permissions } = usePermissions(
    guardrails.length > 0
      ? places.map((node) => ({ key: node.id, action: "iam:setPolicy", node }))
      : []
  );
  // As on the server: a guardrail that blocks changing policies at its own
  // place can still be undone from above, and by system administrators.
  const canChange = ({ node }: Guardrail) => {
    if (user?.isSystemAdmin) return true;
    const own = places.findIndex(({ id }) => id === node.id);
    return own >= 0 && places.slice(own).some(({ id }) => permissions[id]);
  };

  const handleDelete = async (guardrail: Guardrail) => {
    const inherited = guardrail.node.type !== "project";
    const confirmed = await confirmAction({
      title: "Delete guardrail",
      description: `Delete "${guardrail.name}"? ${
        inherited
          ? `It is set on the ${nodeTypeLabel(guardrail.node.type).toLowerCase()} above this project, so every project under it loses the limit too.`
          : "Everyone whose role includes these actions can do them again."
      }`,
      confirmLabel: "Delete",
    });
    if (!confirmed) return;
    try {
      await remove.mutateAsync(guardrail.id);
      toast.success(`Guardrail "${guardrail.name}" deleted`);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to delete guardrail"));
    }
  };

  // Nothing new can be added here, so an empty list has nothing to say, and
  // neither does one that the viewer may not read.
  const isForbidden = query.error instanceof ApiError && query.error.status === 403;
  if (query.isLoading || isForbidden || (query.data && guardrails.length === 0)) return null;

  return (
    <Card>
      <CardHeader>
        <CardTitle
          className="text-lg font-semibold"
          info={`Limits set on ${projectName}, including the ones it inherits.`}
        >
          Guardrails
        </CardTitle>
      </CardHeader>
      <CardContent className="space-y-4">
        <ReplacedByPolicies what="Guardrails" />
        <QueryErrorNotice
          resource="guardrails"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        {(!query.isError || query.data) && (
          <ResourceTable
            columns={["Name", "Forbidden Actions", "Set On", "Applies To", "Status"]}
            isEmpty={false}
            emptyMessage=""
          >
            {guardrails.map((guardrail) => (
              <TableRow key={guardrail.id}>
                <TableCell>
                  <div className="font-medium">{guardrail.name}</div>
                  {guardrail.description && (
                    <div className="text-xs text-muted-foreground">
                      {guardrail.description}
                    </div>
                  )}
                </TableCell>
                <TableCell className="max-w-sm font-mono text-xs whitespace-normal">
                  {guardrail.authored
                    ? "Custom Cedar policy"
                    : guardrail.actions.join(", ") || "All actions"}
                </TableCell>
                <TableCell className="text-foreground/80">
                  {nodeTypeLabel(guardrail.node.type)}
                </TableCell>
                <TableCell className="text-foreground/80">
                  {guardrail.authored
                    ? "As the policy says"
                    : (SHAPE_LABELS[guardrail.shape] ?? guardrail.shape)}
                </TableCell>
                <TableCell>
                  {guardrail.enabled ? (
                    <Badge className="border-transparent bg-success/10 text-success">
                      Enabled
                    </Badge>
                  ) : (
                    <Badge className="border-transparent bg-muted text-foreground/80">
                      Disabled
                    </Badge>
                  )}
                </TableCell>
                <TableCell className="text-right">
                  {canChange(guardrail) && (
                    <>
                      <RowAction
                        icon={Pencil}
                        label={`Edit ${guardrail.name}`}
                        title="Edit"
                        onClick={() => setEditing(guardrail)}
                      />
                      <RowAction
                        icon={Trash2}
                        label={`Delete ${guardrail.name}`}
                        title="Delete"
                        destructive
                        onClick={() => void handleDelete(guardrail)}
                        busy={
                          remove.isPending && remove.variables === guardrail.id
                        }
                      />
                    </>
                  )}
                </TableCell>
              </TableRow>
            ))}
          </ResourceTable>
        )}
      </CardContent>

      {editing && (
        <EditGuardrailDialog
          key={editing.id}
          guardrail={editing}
          onOpenChange={(open) => !open && setEditing(null)}
        />
      )}
    </Card>
  );
}
