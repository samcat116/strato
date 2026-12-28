"use client";

import { useState } from "react";
import { Plus } from "lucide-react";
import * as TabsPrimitive from "@radix-ui/react-tabs";
import { Button } from "@/components/ui/button";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { NoOrganizationSelected, PageLoading, PageMessage } from "@/components/ui/page-states";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { usePermissions } from "@/lib/hooks";
import { useProjectsForOrganization } from "@/lib/hooks/use-projects";
import { useAuth, useOrganization } from "@/providers";
import { RegisterWorkload } from "./register-workload";
import { ConnectWorkloadDialog } from "./connect-workload-dialog";
import { IdentityList } from "./identity-list";
import { Issuers } from "./issuers";
import { useGrantableProjects } from "./use-grantable-projects";

const tabs = [
  { value: "identities", label: "Identities" },
  { value: "issuers", label: "Issuers" },
] as const;

export function WorkloadIdentityPageContent() {
  const { user } = useAuth();
  const { currentOrg, isLoading: isOrgLoading } = useOrganization();
  const organizationId = currentOrg?.id ?? "";
  const [tab, setTab] = useState<string>("identities");
  const [picked, setPicked] = useState<{ organizationId: string; id: string }>();
  const [isConnecting, setIsConnecting] = useState(false);
  const projects = useProjectsForOrganization(organizationId);
  const { permissions, isLoading, error, refetch } = usePermissions(
    organizationId
      ? [
          {
            key: "read",
            action: "iam:readPolicy",
            node: { type: "organization", id: organizationId },
          },
        ]
      : []
  );

  const readable = permissions.read ? (projects.data ?? []) : [];
  const grantableIds = useGrantableProjects(readable.map((project) => project.id));
  const grantable = readable.filter((project) => grantableIds.has(project.id));

  if (isOrgLoading || isLoading) return <PageLoading />;
  if (!currentOrg) return <NoOrganizationSelected />;
  if (!error && !permissions.read) {
    return (
      <PageMessage>
        You need to be an administrator of {currentOrg.name} to see its workload identities.
      </PageMessage>
    );
  }

  return (
    <PageShell>
      <PageHeader
        title="Workload Identity"
        description={
          tab === "identities"
            ? `The machines that can act in ${currentOrg.name}, and what each may do`
            : `Who vouches for ${currentOrg.name}'s machines, and whether it works`
        }
        actions={
          <div className="flex flex-wrap gap-2">
            {user?.isSystemAdmin && permissions.read && (
              <RegisterWorkload
                key={organizationId}
                organization={currentOrg}
                onCreated={(id) => {
                  setTab("identities");
                  setPicked({ organizationId, id });
                }}
              />
            )}
            {grantable.length > 0 && (
              <Button onClick={() => setIsConnecting(true)}>
                <Plus />
                Connect a Workload
              </Button>
            )}
          </div>
        }
      />
      <QueryErrorNotice
        resource="your permissions"
        error={error}
        hasData={permissions.read}
        onRetry={() => void refetch()}
      />
      {permissions.read && (
        <TabsPrimitive.Root value={tab} onValueChange={setTab} className="space-y-6">
          <TabsPrimitive.List className="flex gap-6 border-b border-border text-sm">
            {tabs.map(({ value, label }) => (
              <TabsPrimitive.Trigger
                key={value}
                value={value}
                className="-mb-px cursor-pointer border-b-2 border-transparent pb-2.5 text-muted-foreground outline-none hover:text-foreground focus-visible:ring-2 focus-visible:ring-ring data-[state=active]:border-foreground data-[state=active]:font-medium data-[state=active]:text-foreground"
              >
                {label}
              </TabsPrimitive.Trigger>
            ))}
          </TabsPrimitive.List>
          <TabsPrimitive.Content value="identities">
            <IdentityList
              // Another organization starts over: its projects aren't these.
              key={organizationId}
              organizationId={organizationId}
              pickedId={picked?.organizationId === organizationId ? picked.id : undefined}
              onPick={(id) => setPicked(id ? { organizationId, id } : undefined)}
            />
          </TabsPrimitive.Content>
          <TabsPrimitive.Content value="issuers">
            <Issuers
              organizationId={organizationId}
              organizationName={currentOrg.name}
              isSystemAdmin={!!user?.isSystemAdmin}
            />
          </TabsPrimitive.Content>
        </TabsPrimitive.Root>
      )}
      {isConnecting && (
        <ConnectWorkloadDialog
          projects={grantable}
          onConnected={(id) => {
            setTab("identities");
            setPicked({ organizationId, id });
          }}
          onOpenChange={setIsConnecting}
        />
      )}
    </PageShell>
  );
}
