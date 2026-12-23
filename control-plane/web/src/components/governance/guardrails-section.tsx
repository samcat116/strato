"use client";

import { useState } from "react";
import { Pencil, Plus, Trash2 } from "lucide-react";
import { toast } from "sonner";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import { errorMessage } from "@/lib/errors";
import {
  useDeleteGuardrail,
  useProjectGuardrails,
} from "@/lib/hooks/use-governance";
import { confirmAction } from "@/providers/confirmation-provider";
import { CreateGuardrailDialog } from "./create-guardrail-dialog";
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
  const [createOpen, setCreateOpen] = useState(false);
  const [editing, setEditing] = useState<Guardrail | null>(null);
  const query = useProjectGuardrails(projectId);
  const remove = useDeleteGuardrail();
  const guardrails = query.data ?? [];

  const handleDelete = async (guardrail: Guardrail) => {
    const inherited = guardrail.node.type !== "project";
    const confirmed = await confirmAction({
      title: "Delete guardrail",
      description: `Delete "${guardrail.name}"? ${
        inherited
          ? `It is set on the ${nodeTypeLabel(guardrail.node.type).toLowerCase()} above this project, so every project under it loses the limit too.`
          : "The actions it forbids become available again to everyone whose role includes them."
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

  return (
    <Card>
      <CardHeader className="flex flex-row items-center justify-between space-y-0">
        <div className="space-y-1.5">
          <CardTitle className="text-lg font-semibold">Guardrails</CardTitle>
          <p className="text-sm text-muted-foreground">
            Limits set on {projectName}, including the ones it inherits.
          </p>
        </div>
        <Button size="sm" onClick={() => setCreateOpen(true)}>
          <Plus className="h-4 w-4" />
          Create Guardrail
        </Button>
      </CardHeader>
      <CardContent className="space-y-4">
        <QueryErrorNotice
          resource="guardrails"
          error={query.error}
          hasData={query.data !== undefined}
          onRetry={() => void query.refetch()}
        />
        {(!query.isError || query.data) && (
          <ResourceTable
            columns={["Name", "Forbidden Actions", "Set On", "Applies To", "Status"]}
            isLoading={query.isLoading}
            isEmpty={guardrails.length === 0}
            emptyMessage="No guardrails apply to this project."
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
                </TableCell>
              </TableRow>
            ))}
          </ResourceTable>
        )}
      </CardContent>

      {createOpen && (
        <CreateGuardrailDialog
          projectId={projectId}
          projectName={projectName}
          onOpenChange={setCreateOpen}
        />
      )}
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
