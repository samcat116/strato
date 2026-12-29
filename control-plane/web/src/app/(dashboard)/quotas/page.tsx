"use client";

import { useMemo, useState } from "react";
import { Building2, FolderTree, Boxes, Plus } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Skeleton } from "@/components/ui/skeleton";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { NoOrganizationSelected } from "@/components/ui/page-states";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceReport } from "@/components/quotas/resource-reports";
import { QuotaCard, QuotaDialog } from "@/components/quotas";
import {
  useHierarchy,
  useDeleteQuota,
  usePermissions,
  quotaErrorMessage,
  type QuotaCreateTarget,
} from "@/lib/hooks";
import { useOrganization } from "@/providers";
import { confirmAction } from "@/providers/confirmation-provider";
import type {
  OrganizationHierarchy,
  FolderNode,
  HierarchyQuota,
} from "@/types/api";
import { toast } from "sonner";

interface QuotaScope {
  key: string;
  icon: React.ReactNode;
  label: string;
  sublabel?: string;
  depth: number;
  quotas: HierarchyQuota[];
  target: QuotaCreateTarget;
  environments?: string[];
}

// Flatten the hierarchy tree into a top-down, ordered list of scopes that can
// own quotas: organization -> folders (depth-first) -> projects.
function collectScopes(
  hierarchy: OrganizationHierarchy,
  organizationId: string
): QuotaScope[] {
  const scopes: QuotaScope[] = [];
  const org = hierarchy.organization;

  scopes.push({
    key: `org-${org.id}`,
    icon: <Building2 className="h-4 w-4 text-info" />,
    label: org.name,
    sublabel: "Organization",
    depth: 0,
    quotas: org.quotas,
    target: { scope: "organization", organizationId },
  });

  const addProject = (
    project: OrganizationHierarchy["organization"]["projects"][number],
    depth: number
  ) => {
    scopes.push({
      key: `project-${project.id}`,
      icon: <Boxes className="h-4 w-4 text-success" />,
      label: project.name,
      sublabel: "Project",
      depth,
      quotas: project.quotas,
      target: { scope: "project", projectId: project.id },
      environments: project.environments,
    });
  };

  const walkFolder = (folder: FolderNode, depth: number) => {
    scopes.push({
      key: `folder-${folder.id}`,
      icon: <FolderTree className="h-4 w-4 text-muted-foreground" />,
      label: folder.name,
      sublabel: "Folder",
      depth,
      quotas: folder.quotas,
      target: { scope: "ou", organizationId, ouId: folder.id },
    });
    folder.projects.forEach((p) => addProject(p, depth + 1));
    folder.childOUs.forEach((child) => walkFolder(child, depth + 1));
  };

  org.organizationalUnits.forEach((folder) => walkFolder(folder, 1));
  org.projects.forEach((p) => addProject(p, 1));

  return scopes;
}

export default function QuotasPage() {
  const { currentOrg } = useOrganization();
  const orgId = currentOrg?.id;

  const hierarchyQuery = useHierarchy(orgId);
  const { data: hierarchy, isLoading } = hierarchyQuery;
  const deleteQuota = useDeleteQuota();

  const [dialogOpen, setDialogOpen] = useState(false);
  const [dialogSeq, setDialogSeq] = useState(0);
  const [editingQuota, setEditingQuota] = useState<HierarchyQuota | undefined>();
  const [createTarget, setCreateTarget] = useState<QuotaCreateTarget>();
  const [dialogScopeLabel, setDialogScopeLabel] = useState("");
  const [dialogEnvironments, setDialogEnvironments] = useState<string[]>();

  const scopes = useMemo(
    () => (hierarchy && orgId ? collectScopes(hierarchy, orgId) : []),
    [hierarchy, orgId]
  );

  // The server asks `quota:manage` on the project for a project's quotas, on the
  // organization for its own, and on both the organization and the folder for a
  // folder's.
  const { permissions } = usePermissions([
    ...(orgId
      ? [
          {
            key: "org",
            action: "quota:manage",
            node: { type: "organization" as const, id: orgId },
          },
        ]
      : []),
    ...scopes.flatMap(({ key, target }) => {
      if (target.scope === "organization") return [];
      const node =
        target.scope === "project"
          ? { type: "project" as const, id: target.projectId }
          : { type: "organizational_unit" as const, id: target.ouId };
      return [{ key, action: "quota:manage", node }];
    }),
  ]);
  const canManage = ({ key, target }: QuotaScope) => {
    const onOrganization = permissions["org"] ?? false;
    const onScope = permissions[key] ?? false;
    switch (target.scope) {
      case "organization":
        return onOrganization;
      case "ou":
        return onOrganization && onScope;
      case "project":
        return onScope;
    }
  };

  const openCreate = (scope: QuotaScope) => {
    setEditingQuota(undefined);
    setCreateTarget(scope.target);
    setDialogScopeLabel(scope.label);
    setDialogEnvironments(scope.environments);
    setDialogSeq((n) => n + 1);
    setDialogOpen(true);
  };

  const openEdit = (scope: QuotaScope, quota: HierarchyQuota) => {
    setEditingQuota(quota);
    setCreateTarget(scope.target);
    setDialogScopeLabel(scope.label);
    setDialogEnvironments(scope.environments);
    setDialogSeq((n) => n + 1);
    setDialogOpen(true);
  };

  const deleteConfirmedQuota = async (quota: HierarchyQuota) => {
    if (
      !quota.id ||
      !(await confirmAction({
        title: "Delete quota",
        description: `Delete quota "${quota.name}"? This can't be undone. A quota with active reservations can't be deleted.`,
        confirmLabel: "Delete",
      }))
    ) {
      return;
    }
    try {
      await deleteQuota.mutateAsync(quota.id);
      toast.success(`Quota "${quota.name}" deleted`);
    } catch (err) {
      toast.error(quotaErrorMessage(err, "Failed to delete quota"));
    }
  };

  if (!currentOrg) return <NoOrganizationSelected />;

  return (
    <PageShell>
      <PageHeader
        title="Quotas"
        actions={<ResourceReport key={currentOrg.id} kind="organization" id={currentOrg.id} name={currentOrg.name} />}
        info="Set and monitor resource limits across your organization, folders, and projects"
      />

      <QueryErrorNotice
        resource="quotas"
        error={hierarchyQuery.error}
        hasData={hierarchy !== undefined}
        onRetry={() => void hierarchyQuery.refetch()}
      />

      {isLoading ? (
        <div className="space-y-4">
          <Skeleton className="h-40 w-full bg-muted" />
          <Skeleton className="h-40 w-full bg-muted" />
        </div>
      ) : (
        <div className="space-y-4">
          {scopes.map((scope) => (
            <Card
              key={scope.key}
              className="bg-card border-border"
              style={{ marginLeft: scope.depth * 16 }}
            >
              <CardHeader className="flex flex-row items-center justify-between space-y-0 pb-3">
                <div className="flex items-center gap-2 min-w-0">
                  {scope.icon}
                  <div className="min-w-0">
                    <CardTitle className="text-base font-semibold text-foreground truncate">
                      {scope.label}
                    </CardTitle>
                    {scope.sublabel && (
                      <p className="text-xs text-muted-foreground">{scope.sublabel}</p>
                    )}
                  </div>
                </div>
                {canManage(scope) && (
                  <Button
                    size="sm"
                    variant="outline"
                    className="border-input text-foreground/80 hover:bg-accent shrink-0"
                    onClick={() => openCreate(scope)}
                  >
                    <Plus className="h-4 w-4" />
                    Create Quota
                  </Button>
                )}
              </CardHeader>
              <CardContent>
                {scope.quotas.length === 0 ? (
                  <p className="text-sm text-muted-foreground">
                    No quotas defined at this level.
                  </p>
                ) : (
                  <div className="space-y-3">
                    {scope.quotas.map((quota) => (
                      <QuotaCard
                        key={quota.id}
                        quota={quota}
                        canManage={canManage(scope)}
                        onEdit={(q) => openEdit(scope, q)}
                        onDelete={deleteConfirmedQuota}
                      />
                    ))}
                  </div>
                )}
              </CardContent>
            </Card>
          ))}
        </div>
      )}

      <QuotaDialog
        key={dialogSeq}
        open={dialogOpen}
        onOpenChange={setDialogOpen}
        target={createTarget}
        quota={editingQuota}
        scopeLabel={dialogScopeLabel}
        environments={dialogEnvironments}
      />

    </PageShell>
  );
}
