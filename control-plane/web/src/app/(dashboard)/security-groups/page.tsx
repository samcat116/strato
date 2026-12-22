"use client";

import { useState } from "react";
import { Plus } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useResourceList } from "@/components/ui/resource-list-controls";
import { ProjectRequiredState } from "@/components/ui/project-required-state";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import {
  SecurityGroupTable,
  CreateSecurityGroupDialog,
  EditSecurityGroupDialog,
  SecurityGroupRulesDialog,
} from "@/components/security-groups";
import { useSecurityGroups, useInvalidateSecurityGroups, usePermissions } from "@/lib/hooks";
import { useProjectContext } from "@/providers";
import type { SecurityGroup } from "@/types/api";

export default function SecurityGroupsPage() {
  const [createOpen, setCreateOpen] = useState(false);
  const [editing, setEditing] = useState<SecurityGroup | null>(null);
  // The rules dialog tracks an id (not a group object) so rule mutations show
  // up immediately from the refreshed query data.
  const [rulesGroupId, setRulesGroupId] = useState<string | null>(null);
  const { currentProject, isLoading: projectsLoading } = useProjectContext();
  const {
    data: groups = [],
    isLoading,
    isLoadingError,
    error,
  } = useSecurityGroups(currentProject?.id);
  const invalidateSecurityGroups = useInvalidateSecurityGroups();
  const { permissions } = usePermissions(currentProject ? [{ key: "create", action: "securitygroup:create", node: { type: "project", id: currentProject.id } }] : []);
  const list = useResourceList(groups, (group) => `${group.name} ${group.description ?? ""}`);

  const rulesGroup = groups.find((group) => group.id === rulesGroupId) ?? null;

  return (
    <PageShell>
      <PageHeader
        title="Security Groups"
        description={
          currentProject
            ? `Security groups available in ${currentProject.name}`
            : "Manage the firewall rule sets your VM interfaces attach to"
        }
        actions={
          permissions.create && (
            <Button onClick={() => setCreateOpen(true)}>
              <Plus />
              Create Security Group
            </Button>
          )
        }
      />

      <QueryErrorNotice resource="security groups" error={error} hasData={!isLoadingError} onRetry={() => void invalidateSecurityGroups()} />

      <Card className="bg-card border-border">
        <CardHeader>
          <CardTitle className="text-lg font-semibold text-foreground">
            {projectsLoading
              ? "Loading project…"
              : currentProject
                ? `${currentProject.name} Security Groups (${groups.length})`
                : "Security Groups"
            }
          </CardTitle>
        </CardHeader>
        <CardContent>
          {!projectsLoading && !currentProject ? (
            <ProjectRequiredState resource="Security groups" />
          ) : (
            <>
              <ResourceListControls label="security groups" query={list.query} onQueryChange={list.setQuery} page={list.page} onPageChange={list.setPage} totalPages={list.totalPages} filteredCount={list.filteredCount} totalCount={list.totalCount} pageSize={list.pageSize} />
              <SecurityGroupTable
                groups={list.pageItems}
                isLoading={isLoading || projectsLoading}
                onRefresh={invalidateSecurityGroups}
                onEdit={setEditing}
                onManageRules={(group) => setRulesGroupId(group.id)}
              />
            </>
          )}
        </CardContent>
      </Card>

      <CreateSecurityGroupDialog
        open={createOpen}
        onOpenChange={setCreateOpen}
        onCreated={invalidateSecurityGroups}
      />

      <EditSecurityGroupDialog
        group={editing}
        open={editing !== null}
        onOpenChange={(open) => {
          if (!open) setEditing(null);
        }}
        onUpdated={invalidateSecurityGroups}
      />

      <SecurityGroupRulesDialog
        group={rulesGroup}
        groups={groups}
        open={rulesGroup !== null}
        onOpenChange={(open) => {
          if (!open) setRulesGroupId(null);
        }}
        onChanged={invalidateSecurityGroups}
      />
    </PageShell>
  );
}
