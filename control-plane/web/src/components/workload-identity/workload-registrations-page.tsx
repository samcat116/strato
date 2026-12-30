"use client";

import { PageHeader, PageShell } from "@/components/ui/page-header";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import { useAllOrganizations } from "@/lib/hooks/use-all-organizations";
import { InstallationIssuer } from "./issuers";
import { RegisterWorkload } from "./register-workload";
import { RegistrationsTable } from "./registrations-table";

/** Render it only for system administrators. */
export function WorkloadRegistrationsPageContent() {
  const query = useAllOrganizations();
  const organizations = query.data ?? [];

  return (
    <PageShell>
      <PageHeader
        title="Workload Registrations"
        info="Every machine that can sign in to this installation, and SPIRE, which signs for them"
        actions={<RegisterWorkload organizations={organizations} />}
      />
      <QueryErrorNotice
        resource="organizations"
        error={query.error}
        hasData={query.data !== undefined}
        onRetry={() => void query.refetch()}
      />
      <Tabs defaultValue="registrations" className="space-y-4">
        <TabsList>
          <TabsTrigger value="registrations">Registrations</TabsTrigger>
          <TabsTrigger value="spire">SPIRE and Hosts</TabsTrigger>
        </TabsList>
        <TabsContent value="registrations">
          <RegistrationsTable organizations={organizations} />
        </TabsContent>
        <TabsContent value="spire">
          <InstallationIssuer />
        </TabsContent>
      </Tabs>
    </PageShell>
  );
}
