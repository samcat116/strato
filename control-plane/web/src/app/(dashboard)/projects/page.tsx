"use client";

import { useMemo, useState } from "react";
import { FolderPlus, Plus } from "lucide-react";

import {
  FolderFormDialog,
  MoveFolderDialog,
  flattenFolders,
} from "@/components/folders";
import {
  ProjectFormDialog,
  ProjectTreeTable,
  TransferProjectDialog,
  buildProjectTree,
  projectTreeSearchText,
  type ProjectTreeDialog,
  type ProjectTreeRow,
} from "@/components/projects";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { NoOrganizationSelected } from "@/components/ui/page-states";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import {
  ResourceListControls,
  useLabeledResourceList,
} from "@/components/ui/resource-list-controls";
import {
  useHierarchy,
  usePermissions,
  useProjectsForOrganization,
} from "@/lib/hooks";
import type { Project } from "@/lib/api/projects";
import { useOrganization } from "@/providers";
import type { ActionCheckItem } from "@/types/api";

const NO_PROJECTS: Project[] = [];

const FOLDER_ACTIONS = ["project:create", "folder:create", "folder:update", "folder:delete"];
const PROJECT_ACTIONS = ["project:update", "project:transfer", "project:delete"];
const ORGANIZATION_ACTIONS = ["project:create", "folder:create", "folder:update", "org:update"];

const checks = (
  type: ActionCheckItem["node"]["type"],
  id: string,
  actions: string[]
): ActionCheckItem[] =>
  actions.map((action) => ({ key: `${action}@${id}`, action, node: { type, id } }));

export default function ProjectsPage() {
  const { currentOrg } = useOrganization();
  const orgId = currentOrg?.id;
  const projectsQuery = useProjectsForOrganization(orgId);
  const hierarchyQuery = useHierarchy(orgId);
  const projects = projectsQuery.data ?? NO_PROJECTS;
  const organization = hierarchyQuery.data?.organization;
  const rows = useMemo(
    () => buildProjectTree(projects, organization),
    [projects, organization]
  );
  const folders = useMemo(() => flattenFolders(organization), [organization]);
  const list = useLabeledResourceList(rows, projectTreeSearchText);
  const [dialog, setDialog] = useState<ProjectTreeDialog | null>(null);
  const close = () => setDialog(null);

  // A role on a folder is enough to change it. Taking it out of the place it
  // is in changes that place too, so a move also needs the parent.
  const folderIds = new Set(
    list.pageItems.flatMap((row) =>
      row.kind === "folder" ? [row.folder.id, row.ancestors.at(-1)?.id ?? []].flat() : []
    )
  );
  const { permissions } = usePermissions(
    orgId
      ? [
          ...checks("organization", orgId, ORGANIZATION_ACTIONS),
          ...[...folderIds].flatMap((id) =>
            checks("organizational_unit", id, FOLDER_ACTIONS)
          ),
          ...list.pageItems.flatMap((row) =>
            row.kind === "project" ? checks("project", row.project.id, PROJECT_ACTIONS) : []
          ),
        ]
      : []
  );
  const can = (action: string, id = orgId) => !!permissions[`${action}@${id}`];

  const permissionsFor = (row: ProjectTreeRow) => {
    if (row.kind === "project") {
      const { id } = row.project;
      return {
        canUpdate: can("project:update", id),
        canMove: can("project:transfer", id),
        canDelete: can("project:delete", id),
      };
    }
    const { id, depth } = row.folder;
    return {
      canCreateProject: can("project:create", id),
      canCreateFolder: can("folder:create", id),
      canUpdate: can("folder:update", id),
      canMove:
        can("folder:update", id) &&
        // A parent the viewer can't read is missing from the tree.
        row.ancestors.length >= depth &&
        can("folder:update", row.ancestors.at(-1)?.id),
      canDelete: can("folder:delete", id),
    };
  };

  if (!currentOrg) return <NoOrganizationSelected />;

  const place = { organizationId: currentOrg.id, organizationName: currentOrg.name };

  return (
    <PageShell>
      <PageHeader
        title="Projects"
        info={`The projects in ${currentOrg.name}, and the folders that group them. Access to a folder covers everything in it.`}
        actions={
          <>
            {can("folder:create") && (
              <Button variant="outline" onClick={() => setDialog({ kind: "create-folder" })}>
                <FolderPlus />
                Create Folder
              </Button>
            )}
            {can("project:create") && (
              <Button onClick={() => setDialog({ kind: "create-project" })}>
                <Plus />
                Create Project
              </Button>
            )}
          </>
        }
      />

      <QueryErrorNotice
        resource="projects"
        error={projectsQuery.error}
        hasData={projectsQuery.data !== undefined}
        onRetry={() => void projectsQuery.refetch()}
      />
      <QueryErrorNotice
        resource="folders"
        error={hierarchyQuery.error}
        hasData={hierarchyQuery.data !== undefined}
        onRetry={() => void hierarchyQuery.refetch()}
      />

      <Card>
        <CardContent>
          <ResourceListControls label="projects and folders" {...list.controls} />
          <ProjectTreeTable
            organizationId={currentOrg.id}
            rows={list.pageItems}
            allRows={list.filteredItems}
            isLoading={projectsQuery.isLoading || hierarchyQuery.isLoading}
            isFiltered={
              list.controls.query.trim().length > 0 ||
              list.controls.metadataFilter.filters.length > 0
            }
            permissionsFor={permissionsFor}
            onOpen={setDialog}
          />
        </CardContent>
      </Card>

      {(dialog?.kind === "create-folder" || dialog?.kind === "edit-folder") && (
        <FolderFormDialog
          {...place}
          folder={dialog.kind === "edit-folder" ? dialog.folder : undefined}
          parents={folders}
          initialParentId={dialog.kind === "create-folder" ? dialog.parentId : undefined}
          onClose={close}
        />
      )}
      {dialog?.kind === "move-folder" && (
        <MoveFolderDialog {...place} row={dialog.row} rows={folders} onClose={close} />
      )}
      {(dialog?.kind === "create-project" || dialog?.kind === "edit-project") && (
        <ProjectFormDialog
          {...place}
          folders={folders}
          project={dialog.kind === "edit-project" ? dialog.project : undefined}
          initialFolderId={dialog.kind === "create-project" ? dialog.parentId : undefined}
          canChangeLocation={
            dialog.kind === "edit-project" &&
            can("project:transfer", dialog.project.id) &&
            can("org:update")
          }
          onClose={close}
        />
      )}
      {dialog?.kind === "transfer-project" && (
        <TransferProjectDialog
          open
          onOpenChange={(open) => !open && close()}
          project={dialog.project}
        />
      )}
    </PageShell>
  );
}
