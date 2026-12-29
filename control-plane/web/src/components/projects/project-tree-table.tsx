"use client";

import { useState } from "react";
import Link from "next/link";
import {
  ArrowRightLeft,
  Folder,
  FolderKanban,
  FolderPlus,
  MoreHorizontal,
  Pencil,
  Plus,
  Trash2,
  type LucideIcon,
} from "lucide-react";
import { toast } from "sonner";

import { folderContents, type FolderRow } from "@/components/folders";
import { LabelBadges, metadataTargets, useLabelSelection } from "@/components/metadata";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { ResourceTable } from "@/components/ui/resource-table";
import { RowAction } from "@/components/ui/row-action";
import { TableCell, TableRow } from "@/components/ui/table";
import type { Project } from "@/lib/api/projects";
import { errorMessage } from "@/lib/errors";
import { useDeleteFolder, useDeleteProject } from "@/lib/hooks";
import { confirmAction } from "@/providers/confirmation-provider";
import type { FolderNode } from "@/types/api";
import { rowId, type ProjectTreeRow } from "./project-tree";

/** The dialogs that the page and the rows of its table open. */
export type ProjectTreeDialog =
  | { kind: "create-folder" | "create-project"; parentId?: string }
  | { kind: "edit-folder"; folder: FolderNode }
  | { kind: "move-folder"; row: FolderRow }
  | { kind: "edit-project" | "transfer-project"; project: Project };

/** What the viewer may do with a row. Creating applies to folders only. */
export interface ProjectTreePermissions {
  canCreateFolder?: boolean;
  canCreateProject?: boolean;
  canUpdate: boolean;
  /** Move a folder, or transfer a project to another organization. */
  canMove: boolean;
  canDelete: boolean;
}

interface MenuAction {
  label: string;
  icon: LucideIcon;
  onSelect: () => void;
  destructive?: boolean;
  disabled?: boolean;
}

export function ProjectTreeTable({
  organizationId,
  rows,
  allRows,
  isLoading,
  isFiltered,
  permissionsFor,
  onOpen,
}: {
  organizationId: string;
  rows: ProjectTreeRow[];
  /** The whole filtered list, when `rows` is one page of it. */
  allRows: ProjectTreeRow[];
  isLoading: boolean;
  /** Search results are not a tree, so they show paths instead of indents. */
  isFiltered: boolean;
  permissionsFor: (row: ProjectTreeRow) => ProjectTreePermissions;
  onOpen: (dialog: ProjectTreeDialog) => void;
}) {
  const deleteFolder = useDeleteFolder(organizationId);
  const deleteProject = useDeleteProject();
  const [busyId, setBusyId] = useState<string | null>(null);

  const remove = async (row: ProjectTreeRow) => {
    const { id, name } = row.kind === "folder" ? row.folder : row.project;
    if (
      !(await confirmAction(
        row.kind === "folder"
          ? `Delete folder "${name}"? Roles granted on it are removed too. It can't be deleted while it holds folders or projects, including any you can't see.`
          : `Delete project "${name}"? This can't be undone. A project with VMs can't be deleted.`
      ))
    ) {
      return;
    }
    setBusyId(id);
    try {
      await (row.kind === "folder" ? deleteFolder : deleteProject).mutateAsync(id);
      toast.success(`Deleted "${name}"`);
    } catch (error) {
      toast.error(errorMessage(error, `Failed to delete ${row.kind}`));
    } finally {
      setBusyId(null);
    }
  };

  const menuFor = (row: ProjectTreeRow): MenuAction[] => {
    const can = permissionsFor(row);
    const actions: (MenuAction | false | undefined)[] =
      row.kind === "folder"
        ? [
            can.canCreateProject && {
              label: "Create Project Here",
              icon: Plus,
              onSelect: () => onOpen({ kind: "create-project", parentId: row.folder.id }),
            },
            can.canCreateFolder && {
              label: "Create Folder Here",
              icon: FolderPlus,
              onSelect: () => onOpen({ kind: "create-folder", parentId: row.folder.id }),
            },
            can.canMove && {
              label: "Move",
              icon: ArrowRightLeft,
              onSelect: () => onOpen({ kind: "move-folder", row }),
            },
          ]
        : [
            can.canMove && {
              label: "Transfer",
              icon: ArrowRightLeft,
              onSelect: () => onOpen({ kind: "transfer-project", project: row.project }),
            },
          ];
    const holdsSomething = row.kind === "folder" && folderContents(row.folder) !== null;
    actions.push(
      can.canDelete && {
        label: holdsSomething ? "Delete (not empty)" : "Delete",
        icon: Trash2,
        onSelect: () => void remove(row),
        destructive: true,
        disabled: holdsSomething,
      }
    );
    return actions.filter((action) => !!action);
  };

  const hasActions = rows.some(
    (row) => permissionsFor(row).canUpdate || menuFor(row).length > 0
  );
  const selection = useLabelSelection(
    rows,
    (row) =>
      row.kind === "folder"
        ? metadataTargets.folder(organizationId)(row.folder)
        : metadataTargets.project(row.project),
    allRows
  );

  return (
    <ResourceTable
      selection={selection.table}
      columns={["Name", "Contents", "Environments"]}
      isLoading={isLoading}
      isEmpty={rows.length === 0}
      emptyMessage={
        isFiltered
          ? "No projects or folders match the search and filters."
          : "No projects yet. Create one to organize your VMs and images."
      }
      hasActions={hasActions}
    >
      {rows.map((row, index) => {
        const isFolder = row.kind === "folder";
        const { id, name, description } = isFolder ? row.folder : row.project;
        const Icon = isFolder ? Folder : FolderKanban;
        const menu = menuFor(row);
        // A page can start in the middle of a folder that is on the page before.
        const showsPath = isFiltered || index === 0;
        return (
          <TableRow key={rowId(row)}>
            {selection.cell(row)}
            <TableCell>
              <div
                className="flex items-start gap-2"
                style={
                  isFiltered
                    ? undefined
                    : { paddingLeft: `${row.ancestors.length * 1.5}rem` }
                }
              >
                <Icon
                  aria-label={isFolder ? "Folder" : "Project"}
                  className="mt-0.5 size-4 shrink-0 text-muted-foreground"
                />
                <div>
                  {showsPath && row.ancestors.length > 0 && (
                    <span className="text-muted-foreground">
                      {row.ancestors.map((folder) => `${folder.name} / `).join("")}
                    </span>
                  )}
                  <Link
                    href={isFolder ? `/folders/${id}` : `/projects/${id}`}
                    className="font-medium text-foreground hover:text-info hover:underline"
                  >
                    {name}
                  </Link>
                  {description && (
                    <div className="text-sm text-muted-foreground">{description}</div>
                  )}
                  {!isFolder && row.isMisplaced && (
                    <div className="text-sm text-muted-foreground">
                      Its folder can&apos;t be shown
                    </div>
                  )}
                  <LabelBadges labels={row.labels} />
                </div>
              </div>
            </TableCell>
            <TableCell className="text-muted-foreground">
              {isFolder
                ? (folderContents(row.folder) ?? "Nothing you can see")
                : vmCount(row.project)}
            </TableCell>
            <TableCell>
              {!isFolder && <Environments project={row.project} />}
            </TableCell>
            {hasActions && (
              <TableCell className="text-right whitespace-nowrap">
                {permissionsFor(row).canUpdate && (
                  <RowAction
                    icon={Pencil}
                    label={`Edit ${name}`}
                    title="Edit"
                    disabled={busyId === id}
                    onClick={() =>
                      onOpen(
                        isFolder
                          ? { kind: "edit-folder", folder: row.folder }
                          : { kind: "edit-project", project: row.project }
                      )
                    }
                  />
                )}
                {menu.length > 0 && (
                  <RowMenu name={name} actions={menu} disabled={busyId === id} />
                )}
              </TableCell>
            )}
          </TableRow>
        );
      })}
    </ResourceTable>
  );
}

function vmCount({ vmCount }: Project): string {
  return `${vmCount ?? 0} VM${vmCount === 1 ? "" : "s"}`;
}

function Environments({ project }: { project: Project }) {
  return (
    <div className="flex flex-wrap gap-1">
      {project.environments.map((env) => {
        const isDefault = env === project.defaultEnvironment;
        return (
          <Badge
            key={env}
            variant="outline"
            className={isDefault ? "border-info text-info" : "border-input text-foreground/80"}
          >
            {env}
            {isDefault && " (default)"}
          </Badge>
        );
      })}
    </div>
  );
}

function RowMenu({
  name,
  actions,
  disabled,
}: {
  name: string;
  actions: MenuAction[];
  disabled: boolean;
}) {
  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <Button
          variant="ghost"
          size="sm"
          className="text-foreground/80"
          disabled={disabled}
          aria-label={`More actions for ${name}`}
          title="More actions"
        >
          <MoreHorizontal />
        </Button>
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end">
        {actions.map(({ label, icon: Icon, onSelect, destructive, disabled }) => (
          <DropdownMenuItem
            key={label}
            variant={destructive ? "destructive" : "default"}
            disabled={disabled}
            onClick={onSelect}
          >
            <Icon />
            {label}
          </DropdownMenuItem>
        ))}
      </DropdownMenuContent>
    </DropdownMenu>
  );
}
