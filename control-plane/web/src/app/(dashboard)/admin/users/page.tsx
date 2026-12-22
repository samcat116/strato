"use client";

import { useState } from "react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useResourceList } from "@/components/ui/resource-list-controls";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { PageLoading, SystemAdminRequired } from "@/components/ui/page-states";
import { UserPlus } from "lucide-react";
import { UserTable } from "@/components/users/user-table";
import { CreateUserDialog } from "@/components/users/create-user-dialog";
import { useUsers } from "@/lib/hooks/use-users";
import { useAuth } from "@/providers";

export default function AdminUsersPage() {
  const { user, isLoading: isAuthLoading } = useAuth();
  const isSystemAdmin = !!user?.isSystemAdmin;
  const usersQuery = useUsers(isSystemAdmin);
  const { data: users = [], isLoading } = usersQuery;
  const [createOpen, setCreateOpen] = useState(false);
  const list = useResourceList(users, (entry) => `${entry.displayName} ${entry.username} ${entry.email}`);

  if (isAuthLoading) return <PageLoading />;
  if (!isSystemAdmin) return <SystemAdminRequired task="manage users" />;

  return (
    <PageShell>
      <PageHeader
        title="Users"
        description="Manage all user accounts on this Strato installation"
        actions={
          <Button onClick={() => setCreateOpen(true)}>
              <UserPlus />
              Create User
            </Button>
        }
      />

      <CreateUserDialog open={createOpen} onOpenChange={setCreateOpen} />

      <QueryErrorNotice
        resource="users"
        error={usersQuery.error}
        hasData={usersQuery.data !== undefined}
        onRetry={() => void usersQuery.refetch()}
      />

      <Card className="bg-card border-border">
        <CardHeader>
          <CardTitle className="text-lg font-semibold text-foreground">
            All Users
          </CardTitle>
        </CardHeader>
        <CardContent>
          <ResourceListControls label="users" query={list.query} onQueryChange={list.setQuery} page={list.page} onPageChange={list.setPage} totalPages={list.totalPages} filteredCount={list.filteredCount} totalCount={list.totalCount} pageSize={list.pageSize} />
          <UserTable
            users={list.pageItems}
            isLoading={isLoading}
            currentUserId={user?.id}
          />
        </CardContent>
      </Card>
    </PageShell>
  );
}
