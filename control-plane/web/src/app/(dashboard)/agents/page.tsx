"use client";

import { useState } from "react";
import { Plus } from "lucide-react";
import { Button } from "@/components/ui/button";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useLabeledResourceList } from "@/components/ui/resource-list-controls";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import {
  AgentEnrollments,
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
      ? [{ key: "create", action: "agent:manageEnrollments", node: { type: "organization", id: currentOrg.id } }]
      : []
  );

  const onlineCount = agents.filter((a) => a.isOnline).length;
  const list = useLabeledResourceList(agents, (agent) => `${agent.name} ${agent.hostname} ${agent.status}`);

  return (
    <PageShell>
      <PageHeader
        title="Agents"
        description={
          agents.length > 0
            ? `${onlineCount} of ${agents.length} hypervisor nodes online`
            : "Manage your hypervisor nodes"
        }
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

      <div>
        <ResourceListControls label="agents" {...list.controls} />
        <AgentTable agents={list.pageItems} allItems={list.filteredItems} isLoading={isLoading} />
      </div>

      {/* Not gated on `create`: a folder's manager sees that folder's rows. */}
      {currentOrg && (
        <AgentEnrollments organizationId={currentOrg.id} />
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
