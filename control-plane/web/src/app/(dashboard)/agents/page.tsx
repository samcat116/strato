"use client";

import { useState } from "react";
import { Plus } from "lucide-react";
import { Button } from "@/components/ui/button";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useCursorResourceList } from "@/components/ui/resource-list-controls";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import {
  AgentEnrollments,
  AgentTable,
  CreateEnrollmentDialog,
} from "@/components/agents";
import { useAgentPage, useInvalidateAgents, usePermissions } from "@/lib/hooks";
import { useOrganization } from "@/providers";

export default function AgentsPage() {
  const { currentOrg } = useOrganization();
  return <AgentsList key={currentOrg?.id ?? "all"} />;
}

function AgentsList() {
  const [createEnrollmentOpen, setCreateEnrollmentOpen] = useState(false);
  const list = useCursorResourceList();
  const agentsQuery = useAgentPage(list.cursor, list.query, list.filters);
  const { data, isLoading, isPlaceholderData } = agentsQuery;
  const agents = data?.items ?? [];
  const invalidateAgents = useInvalidateAgents();
  const { currentOrg } = useOrganization();
  const { permissions } = usePermissions(
    currentOrg
      ? [{ key: "create", action: "agent:manageEnrollments", node: { type: "organization", id: currentOrg.id } }]
      : []
  );

  const onlineCount = agents.filter((a) => a.isOnline).length;

  return (
    <PageShell>
      <PageHeader
        title="Agents"
        description={
          agents.length > 0
            ? `${onlineCount} of ${agents.length} hypervisor nodes online on this page`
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
        {/* A cursor only continues the search that it came from. */}
        <ResourceListControls
          label="agents"
          {...list.controls(agents, isPlaceholderData ? undefined : data?.nextCursor)}
        />
        {data?.nextCursor && !agents.length ? (
          <p>No matches on this page. Check the next page for more results.</p>
        ) : (
          <AgentTable agents={agents} isLoading={isLoading} />
        )}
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
