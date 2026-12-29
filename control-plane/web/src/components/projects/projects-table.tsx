"use client";

import { RowAction } from "@/components/ui/row-action";
import { LabelBadges, metadataTargets, useLabelSelection } from "@/components/metadata";
import { ResourceTable } from "@/components/ui/resource-table";
import { errorMessage } from "@/lib/errors";
import { confirmAction } from "@/providers/confirmation-provider";

import { useState } from "react";
import Link from "next/link";
import {
  ArrowRightLeft,
  Building2,
  ChevronRight,
  CircleHelp,
  Folder,
  MoreHorizontal,
  Pencil,
  Trash2,
} from "lucide-react";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { useDeleteProject } from "@/lib/hooks";
import type { Project } from "@/lib/api/projects";
import type { ProjectTableRow } from "./project-table-model";
import { toast } from "sonner";

interface ProjectsTableProps {
  rows: ProjectTableRow[];
  organizationName: string;
  isLoading?: boolean;
  actionsFor: (project: Project) => {
    canUpdate: boolean;
    canTransfer: boolean;
    canDelete: boolean;
  };
  onEdit: (project: Project) => void;
  onTransfer: (project: Project) => void;
  emptyMessage?: string;
}

export function ProjectsTable({
  rows,
  organizationName,
  isLoading,
  actionsFor,
  onEdit,
  onTransfer,
  emptyMessage = "No projects yet. Create one to organize your VMs and images.",
}: ProjectsTableProps) {
  const deleteProject = useDeleteProject();
  const [pendingId, setPendingId] = useState<string | null>(null);

  const handleDelete = async (project: Project) => {
    if (
      !await confirmAction(
        `Delete project "${project.name}"? This can't be undone. A project with VMs can't be deleted.`
      )
    ) {
      return;
    }
    setPendingId(project.id);
    try {
      await deleteProject.mutateAsync(project.id);
      toast.success(`Deleted "${project.name}"`);
    } catch (error) {
      toast.error(
        errorMessage(error, "Failed to delete project")
      );
    } finally {
      setPendingId(null);
    }
  };

  const hasAnyActions = rows.some((row) => {
    const actions = actionsFor(row.project);
    return actions.canUpdate || actions.canTransfer || actions.canDelete;
  });

  const selection = useLabelSelection(rows, ({ project }) => metadataTargets.project(project));

  return (
    <ResourceTable
      selection={selection.table}
      columns={[
        "Project",
        "Location",
        "Environments",
        { label: "VMs", align: "right" },
      ]}
      isLoading={isLoading}
      isEmpty={rows.length === 0}
      emptyMessage={emptyMessage}
      hasActions={hasAnyActions}
    >
      {rows.map((row) => {
        const { project, folderPath } = row;
        const actions = actionsFor(project);
        const hasOverflowActions = actions.canTransfer || actions.canDelete;

        return (
          <TableRow key={project.id}>
          {selection.cell(row)}
          <TableCell>
            <Link
              href={`/projects/${project.id}`}
              className="font-medium text-foreground hover:text-info hover:underline"
            >
              {project.name}
            </Link>
            {project.description && (
              <div className="text-sm text-muted-foreground">
                {project.description}
              </div>
            )}
            <LabelBadges labels={project.labels} />
          </TableCell>
          <TableCell>
            {folderPath === null ? (
              <div className="flex min-w-44 items-center gap-1.5 text-sm text-muted-foreground">
                <CircleHelp className="h-3.5 w-3.5 shrink-0" />
                <span>Location unavailable</span>
              </div>
            ) : (
              <div
                className="flex min-w-44 items-center gap-1 text-sm text-muted-foreground"
                aria-label={[organizationName, ...folderPath].join(" / ")}
              >
                <Building2 className="h-3.5 w-3.5 shrink-0" />
                <span className="truncate">{organizationName}</span>
                {folderPath.map((folder, index) => (
                  <span
                    key={`${folder}-${index}`}
                    className="flex min-w-0 items-center gap-1"
                  >
                    <ChevronRight className="h-3 w-3 shrink-0" />
                    <Folder className="h-3.5 w-3.5 shrink-0" />
                    <span className="truncate">{folder}</span>
                  </span>
                ))}
              </div>
            )}
          </TableCell>
          <TableCell>
            <div className="flex flex-wrap gap-1">
              {project.environments.map((env) => (
                <Badge
                  key={env}
                  variant="outline"
                  className={
                    env === project.defaultEnvironment
                      ? "border-info text-info"
                      : "border-input text-foreground/80"
                  }
                >
                  {env}
                  {env === project.defaultEnvironment && " (default)"}
                </Badge>
              ))}
            </div>
          </TableCell>
          <TableCell className="text-right text-foreground">
            {project.vmCount ?? 0}
          </TableCell>
          {hasAnyActions && (
            <TableCell className="text-right">
              <div className="flex items-center justify-end gap-1">
                {actions.canUpdate && (
                  <RowAction
                    icon={Pencil}
                    label={`Edit ${project.name}`}
                    title="Edit"
                    onClick={() => onEdit(project)}
                    disabled={pendingId === project.id}
                  />
                )}
                {hasOverflowActions && (
                  <DropdownMenu>
                    <DropdownMenuTrigger asChild>
                      <Button
                        variant="ghost"
                        size="sm"
                        className="text-foreground/80"
                        disabled={pendingId === project.id}
                        aria-label={`More actions for ${project.name}`}
                        title="More actions"
                      >
                        <MoreHorizontal />
                      </Button>
                    </DropdownMenuTrigger>
                    <DropdownMenuContent
                      className="bg-card border-border"
                      align="end"
                    >
                      {actions.canTransfer && (
                        <DropdownMenuItem
                          onClick={() => onTransfer(project)}
                          className="text-foreground focus:bg-accent focus:text-accent-foreground cursor-pointer"
                        >
                          <ArrowRightLeft className="h-4 w-4" />
                          Transfer
                        </DropdownMenuItem>
                      )}
                      {actions.canDelete && (
                        <DropdownMenuItem
                          onClick={() => handleDelete(project)}
                          className="text-destructive focus:bg-accent focus:text-destructive cursor-pointer"
                        >
                          <Trash2 className="h-4 w-4" />
                          Delete
                        </DropdownMenuItem>
                      )}
                    </DropdownMenuContent>
                  </DropdownMenu>
                )}
              </div>
            </TableCell>
          )}
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}
