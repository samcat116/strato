"use client";

import { useState } from "react";
import Link from "next/link";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { ResourceListControls, useResourceList } from "@/components/ui/resource-list-controls";
import { PageHeader, PageShell } from "@/components/ui/page-header";
import { PageLoading, SystemAdminRequired } from "@/components/ui/page-states";
import { UserPlus } from "lucide-react";
import { INSTALLATION } from "@/components/policies/policy-model";
import { UserTable } from "@/components/users/user-table";
import { CreateUserDialog } from "@/components/users/create-user-dialog";
import { useAccessPolicies } from "@/lib/hooks";
import { useUsers } from "@/lib/hooks/use-users";
import { useAuth } from "@/providers";
import type { AccessPolicy } from "@/types/api";

/** Service accounts have no row in the table, but some can do as much as a system admin. */
function SystemAdminAccounts({ policies }: { policies: AccessPolicy[] }) {
  const accounts = policies
    .filter(({ ended }) => !ended)
    .flatMap((policy) =>
      policy.who.filter(({ type }) => type === "service_account").map((account) => ({ account, policy }))
    );
  if (accounts.length === 0) return null;
  return (
    <p className="text-sm text-muted-foreground">
      Service accounts that are system admin:{" "}
      {accounts.map(({ account, policy }, index) => (
        <span key={`${policy.id} ${account.id}`}>
          {index > 0 && ", "}
          <Link href={`/access/policies/${policy.id}`} className="text-foreground underline">
            {account.name ?? account.id}
          </Link>
        </span>
      ))}
    </p>
  );
}

export default function AdminUsersPage() {
  const { user, isLoading: isAuthLoading } = useAuth();
  const isSystemAdmin = !!user?.isSystemAdmin;
  const usersQuery = useUsers(isSystemAdmin);
  const { data: users = [], isLoading } = usersQuery;
  const adminPoliciesQuery = useAccessPolicies(
    isSystemAdmin ? { where: `${INSTALLATION.type}/${INSTALLATION.id}` } : null
  );
  const [createOpen, setCreateOpen] = useState(false);
  const list = useResourceList(users, (entry) => `${entry.displayName} ${entry.username} ${entry.email}`);

  if (isAuthLoading) return <PageLoading />;
  if (!isSystemAdmin) return <SystemAdminRequired task="manage users" />;

  return (
    <PageShell>
      <PageHeader
        title="Users"
        info="Manage all user accounts on this Strato installation"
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
      <QueryErrorNotice
        resource="system admin policies"
        error={adminPoliciesQuery.error}
        hasData={adminPoliciesQuery.data !== undefined}
        onRetry={() => void adminPoliciesQuery.refetch()}
      />

      <SystemAdminAccounts policies={adminPoliciesQuery.data ?? []} />

      <Card className="bg-card border-border">
        <CardContent>
          <ResourceListControls label="users" {...list.controls} />
          <UserTable
            users={list.pageItems}
            adminPolicies={adminPoliciesQuery.data ?? []}
            isLoading={isLoading}
            currentUserId={user?.id}
          />
        </CardContent>
      </Card>
    </PageShell>
  );
}
