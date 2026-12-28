"use client";

import { useState } from "react";
import { Plus, Users, UsersRound } from "lucide-react";

import {
  AddGroupDialog,
  AddMemberDialog,
  GroupGrantsTable,
  MembersTable,
} from "@/components/role-grants";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs";
import type { GrantScope } from "@/lib/api/role-grants";
import { useFolderMembers, usePermissions } from "@/lib/hooks";

/** Who holds a role on a folder, and so on every project below it. */
export function FolderAccessSection({
  organizationId,
  folderId,
}: {
  organizationId: string;
  folderId: string;
}) {
  const node = { type: "organizational_unit" as const, id: folderId };
  const { permissions, isLoading: permissionsLoading } = usePermissions([
    { key: "read_policy", action: "iam:readPolicy", node },
    { key: "set_policy", action: "iam:setPolicy", node },
  ]);
  const canManage = permissions.set_policy;
  const query = useFolderMembers(
    organizationId,
    folderId,
    permissions.read_policy
  );
  const users = query.data?.users ?? [];
  const groups = query.data?.groups ?? [];
  const isLoading = permissionsLoading || query.isLoading;
  const [adding, setAdding] = useState<"user" | "group" | null>(null);

  const scope: GrantScope = { type: "folder", id: folderId, organizationId };

  const userButton = (
    <Button size="sm" onClick={() => setAdding("user")}>
      <Plus />
      Add Member
    </Button>
  );
  const groupButton = (
    <Button size="sm" onClick={() => setAdding("group")}>
      <Plus />
      Grant Group
    </Button>
  );

  return (
    <Card>
      <CardHeader>
        <CardTitle
          className="text-lg font-semibold"
          info="A role granted here applies to every folder and project inside."
        >
          Members &amp; Access
        </CardTitle>
        {!permissionsLoading && !canManage && (
          <p className="text-sm text-muted-foreground">
            You need the folder admin role to change access.
          </p>
        )}
      </CardHeader>
      <CardContent>
        {!permissionsLoading && !permissions.read_policy ? (
          <div className="space-y-4 py-8 text-center">
            <p className="text-muted-foreground">
              You do not have permission to see who has access to this folder.
            </p>
            {/* Granting is its own permission, so it can be held without this one. */}
            {canManage && (
              <div className="flex justify-center gap-2">
                {userButton}
                {groupButton}
              </div>
            )}
          </div>
        ) : (
          <>
            <QueryErrorNotice
              resource="folder access"
              error={query.error}
              hasData={query.data !== undefined}
              onRetry={() => void query.refetch()}
            />
            <Tabs defaultValue="users">
              <TabsList className="mb-4">
                <TabsTrigger value="users">
                  <Users />
                  Users ({users.length})
                </TabsTrigger>
                <TabsTrigger value="groups">
                  <UsersRound />
                  Groups ({groups.length})
                </TabsTrigger>
              </TabsList>
              <TabsContent value="users">
                {canManage && (
                  <div className="mb-3 flex justify-end">{userButton}</div>
                )}
                <MembersTable
                  scope={scope}
                  members={users}
                  isLoading={isLoading}
                  canManage={canManage}
                />
              </TabsContent>
              <TabsContent value="groups">
                {canManage && (
                  <div className="mb-3 flex justify-end">{groupButton}</div>
                )}
                <GroupGrantsTable
                  scope={scope}
                  grants={groups}
                  isLoading={isLoading}
                  canManage={canManage}
                />
              </TabsContent>
            </Tabs>
          </>
        )}
      </CardContent>

      <AddMemberDialog
        scope={scope}
        open={adding === "user"}
        onOpenChange={(open) => !open && setAdding(null)}
      />
      <AddGroupDialog
        scope={scope}
        organizationId={organizationId}
        excludeGroupIds={groups.map((group) => group.groupId)}
        open={adding === "group"}
        onOpenChange={(open) => !open && setAdding(null)}
      />
    </Card>
  );
}
