"use client";

import { useMemo, useState } from "react";
import { Plus, Search, X } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { MetadataFilterBar } from "@/components/metadata/metadata-filter-bar";
import { useMetadataFilters } from "@/components/ui/resource-list-controls";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { PageMessage } from "@/components/ui/page-states";
import {
  ProjectsTable,
  ProjectFormDialog,
  TransferProjectDialog,
} from "@/components/projects";
import {
  buildProjectFolderOptions,
  buildProjectTableRows,
} from "@/components/projects/project-table-model";
import {
  useHierarchy,
  usePermissions,
  useProjectsForOrganization,
} from "@/lib/hooks";
import { useOrganization } from "@/providers";
import type { Project } from "@/lib/api/projects";

const NO_PROJECTS: Project[] = [];

export default function ProjectsPage() {
  const { currentOrg } = useOrganization();
  const orgId = currentOrg?.id;

  const projectsQuery = useProjectsForOrganization(orgId);
  const { data: projects = NO_PROJECTS, isLoading: projectsLoading } = projectsQuery;
  const { matching, bar: filterBar } = useMetadataFilters(projects);
  const hierarchyQuery = useHierarchy(orgId);
  const { permissions } = usePermissions([
    ...(orgId
      ? [
          {
            key: "create",
            action: "project:create",
            node: { type: "organization" as const, id: orgId },
          },
          {
            key: "update_organization",
            action: "org:update",
            node: { type: "organization" as const, id: orgId },
          },
        ]
      : []),
    ...projects.flatMap((project) => [
      {
        key: `update:${project.id}`,
        action: "project:update",
        node: { type: "project" as const, id: project.id },
      },
      {
        key: `transfer:${project.id}`,
        action: "project:transfer",
        node: { type: "project" as const, id: project.id },
      },
      {
        key: `delete:${project.id}`,
        action: "project:delete",
        node: { type: "project" as const, id: project.id },
      },
    ]),
  ]);
  const canCreate = permissions.create;

  const [query, setQuery] = useState("");
  const [createOpen, setCreateOpen] = useState(false);
  const [editProject, setEditProject] = useState<Project | null>(null);
  const [transferProject, setTransferProject] = useState<Project | null>(null);

  const organizationHierarchy = hierarchyQuery.data?.organization;
  const rows = useMemo(
    () => buildProjectTableRows(matching, organizationHierarchy, query),
    [matching, organizationHierarchy, query]
  );
  const folderOptions = useMemo(
    () => buildProjectFolderOptions(organizationHierarchy),
    [organizationHierarchy]
  );

  if (!currentOrg) {
    return (
      <PageMessage>
        Select an organization to manage its projects.
      </PageMessage>
    );
  }

  const isSearching = query.trim().length > 0;

  return (
    <PageShell>
      <PageHeader
        title="Projects"
        info={`All projects in ${currentOrg.name}, organized by their place in the hierarchy`}
        actions={
          canCreate && (
            <Button onClick={() => setCreateOpen(true)}>
              <Plus />
              Create Project
            </Button>
          )
        }
      />

      <QueryErrorNotice
        resource="projects"
        error={projectsQuery.error}
        hasData={projectsQuery.data !== undefined}
        onRetry={() => void projectsQuery.refetch()}
      />
      <QueryErrorNotice
        resource="project hierarchy"
        error={hierarchyQuery.error}
        hasData={hierarchyQuery.data !== undefined}
        onRetry={() => void hierarchyQuery.refetch()}
      />

      <div className="overflow-hidden rounded-lg border border-border bg-card">
        <div className="flex flex-col gap-3 border-b border-border px-4 py-4 sm:flex-row sm:items-center sm:justify-between">
          <div className="relative w-full sm:w-80">
            <Search className="absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-muted-foreground" />
            <Input
              value={query}
              onChange={(event) => setQuery(event.target.value)}
              placeholder="Search projects or locations..."
              className="bg-background border-border text-foreground pl-9 pr-9"
            />
            {isSearching && (
              <button
                type="button"
                onClick={() => setQuery("")}
                className="absolute right-3 top-1/2 -translate-y-1/2 text-muted-foreground hover:text-foreground"
                aria-label="Clear search"
              >
                <X className="h-4 w-4" />
              </button>
            )}
          </div>
          <div className="text-sm text-muted-foreground sm:text-right">
            <p aria-live="polite">
              {rows.length} of {projects.length}
            </p>
            {!canCreate && (
              <p className="text-xs">
                You do not have permission to create projects.
              </p>
            )}
          </div>
        </div>

        <div className="border-b border-border px-4 py-3">
          <MetadataFilterBar {...filterBar} />
        </div>

        <ProjectsTable
          rows={rows}
          organizationName={currentOrg.name}
          isLoading={projectsLoading || hierarchyQuery.isLoading}
          actionsFor={(project) => ({
            canUpdate: permissions[`update:${project.id}`],
            canTransfer: permissions[`transfer:${project.id}`],
            canDelete: permissions[`delete:${project.id}`],
          })}
          onEdit={setEditProject}
          onTransfer={setTransferProject}
          emptyMessage={
            isSearching || filterBar.filters.length > 0
              ? "No projects match the search and filters."
              : "No projects yet. Create one to organize your VMs and images."
          }
        />
      </div>

      <ProjectFormDialog
        open={createOpen}
        onOpenChange={setCreateOpen}
        organizationId={currentOrg.id}
        organizationName={currentOrg.name}
        folderOptions={folderOptions}
      />

      <ProjectFormDialog
        open={!!editProject}
        onOpenChange={(open) => !open && setEditProject(null)}
        organizationId={currentOrg.id}
        organizationName={currentOrg.name}
        folderOptions={folderOptions}
        project={editProject}
        canChangeLocation={
          !!editProject &&
          permissions[`transfer:${editProject.id}`] &&
          permissions.update_organization
        }
      />

      <TransferProjectDialog
        open={!!transferProject}
        onOpenChange={(open) => !open && setTransferProject(null)}
        project={transferProject}
      />
    </PageShell>
  );
}
