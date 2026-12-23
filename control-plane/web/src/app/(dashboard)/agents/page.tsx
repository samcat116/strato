"use client";

import { useState } from "react";
import { Plus } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useResourceList } from "@/components/ui/resource-list-controls";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import {
  AgentEnrollmentsCard,
  AgentTable,
  CreateEnrollmentDialog,
} from "@/components/agents";
import { useAgents, useInvalidateAgents, usePermissions } from "@/lib/hooks";
import { useOrganization } from "@/providers";

export default function AgentsPage() {
  const [createEnrollmentOpen, setCreateEnrollmentOpen] = useState(false);
  const agentsQuery = useAgents();
  const { data: agents = [], isLoading } = agentsQuery;
  const invalidateAgents = useInvalidateAgents();
  const { currentOrg } = useOrganization();
  const { permissions } = usePermissions(
    currentOrg
      ? [{ key: "create", action: "agent:manage", node: { type: "organization", id: currentOrg.id } }]
      : []
  );

  const onlineCount = agents.filter((a) => a.isOnline).length;
  const offlineCount = agents.filter((a) => !a.isOnline).length;
  const list = useResourceList(agents, (agent) => `${agent.name} ${agent.hostname} ${agent.status}`);

  return (
    <PageShell>
      <PageHeader
        title="Agents"
        description="Manage your hypervisor nodes"
        actions={
          permissions.create && (
            <Button onClick={() => setCreateEnrollmentOpen(true)}>
              <Plus />
              Add Agent
            </Button>
          )
        }
      />

      <QueryErrorNotice
        resource="compute agents"
        error={agentsQuery.error}
        hasData={agentsQuery.data !== undefined}
        onRetry={() => void agentsQuery.refetch()}
      />

      {/* Stats */}
      <div className="grid grid-cols-1 md:grid-cols-3 gap-4">
        <Card className="bg-card border-border">
          <CardHeader className="pb-2">
            <CardTitle className="text-sm font-medium text-muted-foreground">
              Total Agents
            </CardTitle>
          </CardHeader>
          <CardContent>
            <div className="text-2xl font-bold text-foreground">
              {agents.length}
            </div>
          </CardContent>
        </Card>
        <Card className="bg-card border-border">
          <CardHeader className="pb-2">
            <CardTitle className="text-sm font-medium text-muted-foreground">
              Online
            </CardTitle>
          </CardHeader>
          <CardContent>
            <div className="text-2xl font-bold text-success">
              {onlineCount}
            </div>
          </CardContent>
        </Card>
        <Card className="bg-card border-border">
          <CardHeader className="pb-2">
            <CardTitle className="text-sm font-medium text-muted-foreground">
              Offline
            </CardTitle>
          </CardHeader>
          <CardContent>
            <div className="text-2xl font-bold text-destructive">{offlineCount}</div>
          </CardContent>
        </Card>
      </div>

      {/* Agent List */}
      <Card className="bg-card border-border">
        <CardHeader>
          <CardTitle className="text-lg font-semibold text-foreground">
            Registered Agents
          </CardTitle>
        </CardHeader>
        <CardContent>
          <ResourceListControls label="agents" {...list.controls} />
          <AgentTable agents={list.pageItems} isLoading={isLoading} />
        </CardContent>
      </Card>

      {/* Not gated on `create`: a folder's manager sees that folder's rows. */}
      {currentOrg && (
        <AgentEnrollmentsCard organizationId={currentOrg.id} />
      )}

      {/* Create Enrollment Dialog */}
      <CreateEnrollmentDialog
        open={createEnrollmentOpen}
        onOpenChange={setCreateEnrollmentOpen}
        onCreated={invalidateAgents}
      />
    </PageShell>
  );
}
