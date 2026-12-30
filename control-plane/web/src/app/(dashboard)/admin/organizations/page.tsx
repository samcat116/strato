"use client";

import Link from "next/link";
import { useState } from "react";
import { Plus } from "lucide-react";
import { CreateOrganizationDialog } from "@/components/layout/create-organization-dialog";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { PageLoading, SystemAdminRequired } from "@/components/ui/page-states";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useResourceList } from "@/components/ui/resource-list-controls";
import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import { formatDate } from "@/lib/format-time";
import { useAllOrganizations } from "@/lib/hooks/use-all-organizations";
import { useAuth, useOrganization } from "@/providers";
import type { Organization } from "@/types/api";

const searchText = ({ name, description }: Organization) => `${name} ${description}`;

export default function OrganizationsPage() {
  const { user, isLoading } = useAuth();

  if (isLoading) return <PageLoading />;
  if (!user?.isSystemAdmin) return <SystemAdminRequired task="see all organizations" />;
  return <OrganizationsContent />;
}

function OrganizationsContent() {
  const { organizations: mine, refresh } = useOrganization();
  const query = useAllOrganizations();
  const list = useResourceList(query.data ?? [], searchText);
  const [isCreating, setIsCreating] = useState(false);

  return (
    <PageShell>
      <PageHeader
        title="Organizations"
        info="Every organization on this Strato installation, whether or not you are a member"
        actions={
          <Button onClick={() => setIsCreating(true)}>
            <Plus />
            Create Organization
          </Button>
        }
      />
      <CreateOrganizationDialog
        open={isCreating}
        onOpenChange={setIsCreating}
        onCreated={() => {
          void refresh();
          void query.refetch();
        }}
      />
      <QueryErrorNotice
        resource="organizations"
        error={query.error}
        hasData={query.data !== undefined}
        onRetry={() => void query.refetch()}
      />
      <Card>
        <CardContent>
          <ResourceListControls label="organizations" {...list.controls} />
          <ResourceTable
            columns={["Name", "Description", "Created"]}
            hasActions={false}
            isLoading={query.isLoading}
            isEmpty={list.pageItems.length === 0}
            emptyMessage="No organizations found."
          >
            {list.pageItems.map((organization) => (
              <TableRow key={organization.id}>
                <TableCell>
                  <Link
                    href={`/settings/organization?id=${organization.id}`}
                    className="font-medium hover:underline"
                  >
                    {organization.name}
                  </Link>
                  {mine.some(({ id }) => id === organization.id) && (
                    <Badge variant="secondary" className="ml-2 bg-muted text-foreground/80">
                      Member
                    </Badge>
                  )}
                </TableCell>
                <TableCell className="whitespace-normal text-foreground/80">
                  {organization.description || "—"}
                </TableCell>
                <TableCell className="text-muted-foreground">
                  {formatDate(organization.createdAt)}
                </TableCell>
              </TableRow>
            ))}
          </ResourceTable>
        </CardContent>
      </Card>
    </PageShell>
  );
}
