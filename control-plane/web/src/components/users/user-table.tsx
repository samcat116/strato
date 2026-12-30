"use client";

import { RowAction } from "@/components/ui/row-action";
import { ResourceTable } from "@/components/ui/resource-table";
import { formatDate } from "@/lib/format-time";

import { useState } from "react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { Pencil, ShieldPlus, Trash2 } from "lucide-react";
import { TableCell, TableRow } from "@/components/ui/table";
import { Badge } from "@/components/ui/badge";
import { endText, INSTALLATION, lastDay } from "@/components/policies/policy-model";
import { EditUserDialog } from "./edit-user-dialog";
import { useDeleteUser, userErrorMessage } from "@/lib/hooks/use-users";
import { confirmAction } from "@/providers/confirmation-provider";
import { toast } from "sonner";
import type { AccessPolicy, User, UserSource } from "@/types/api";

// How the account was provisioned. `local` accounts are created in Strato
// (admin-added or self-registered); `scim`/`oidc` are owned by an external IdP.
const SOURCE_BADGE: Record<UserSource, { label: string; className: string }> = {
  local: { label: "Local", className: "bg-muted text-foreground/80" },
  scim: { label: "SCIM", className: "bg-info/10 text-info" },
  oidc: { label: "SSO", className: "bg-highlight/10 text-highlight" },
};

function SourceBadge({ source }: { source: UserSource }) {
  const { label, className } = SOURCE_BADGE[source] ?? SOURCE_BADGE.local;
  return <Badge className={`${className} border-transparent`}>{label}</Badge>;
}

/** A person's role, linked to the policies that make or made them system admin. */
function RoleBadges({ user, policies }: { user: User; policies: AccessPolicy[] }) {
  // The list of policies can lag behind the list of users, or fail to load.
  const isCovered = policies.some((policy) => !policy.ended);
  return (
    <div className="flex flex-wrap gap-1">
      {user.isSystemAdmin && !isCovered && (
        <Badge className="bg-highlight/20 text-highlight border-transparent">System Admin</Badge>
      )}
      {!user.isSystemAdmin && !isCovered && (
        <Badge className="bg-muted text-foreground/80 border-transparent">User</Badge>
      )}
      {policies.map((policy) => (
        <Badge
          key={policy.id}
          asChild
          className={
            policy.ended
              ? "bg-muted text-muted-foreground border-transparent hover:underline"
              : "bg-highlight/20 text-highlight border-transparent hover:underline"
          }
        >
          <Link href={`/access/policies/${policy.id}`} title={`Open the policy ${policy.name}`}>
            System Admin
            {policy.until &&
              (policy.ended ? ` ended ${lastDay(policy.until)}` : ` until ${endText(policy.until)}`)}
          </Link>
        </Badge>
      ))}
    </div>
  );
}

interface UserTableProps {
  users: User[];
  /** The policies that make people system admins. */
  adminPolicies: AccessPolicy[];
  isLoading?: boolean;
  currentUserId?: string;
}

export function UserTable({ users, adminPolicies, isLoading, currentUserId }: UserTableProps) {
  const router = useRouter();
  const deleteUser = useDeleteUser();
  const [editTarget, setEditTarget] = useState<User | null>(null);

  const handleDelete = async (user: User) => {
    const confirmed = await confirmAction({
      title: `Delete ${user.username}?`,
      description:
        "This permanently deletes the user account and its passkeys, and can't be undone." +
        (user.id === currentUserId
          ? " This is your own account, so you will be signed out."
          : ""),
      confirmLabel: "Delete",
    });
    if (!confirmed) return;

    try {
      await deleteUser.mutateAsync(user.id);
      toast.success(`User "${user.username}" deleted`);
    } catch (error) {
      toast.error(userErrorMessage(error, "Failed to delete user"));
    }
  };

  return (
    <>
      <ResourceTable
        columns={[
          "Username",
          "Display Name",
          "Email",
          "Role",
          "Source",
          "Created",
        ]}
        isLoading={isLoading}
        isEmpty={users.length === 0}
        emptyMessage="No users found."
      >
        {users.map((user) => (
          <TableRow key={user.id}>
            <TableCell>
              <span className="font-medium text-foreground">
                {user.username}
              </span>
              {user.id === currentUserId && (
                <Badge
                  variant="secondary"
                  className="ml-2 bg-muted text-foreground/80"
                >
                  You
                </Badge>
              )}
            </TableCell>
            <TableCell className="text-foreground/80">
              {user.displayName}
            </TableCell>
            <TableCell className="text-foreground/80">{user.email}</TableCell>
            <TableCell>
              <RoleBadges
                user={user}
                policies={adminPolicies.filter((policy) =>
                  policy.who.some(({ id }) => id.toLowerCase() === user.id.toLowerCase())
                )}
              />
            </TableCell>
            <TableCell>
              <SourceBadge source={user.source} />
            </TableCell>
            <TableCell className="text-muted-foreground text-sm">
              {user.createdAt
                ? formatDate(user.createdAt)
                : "—"}
            </TableCell>
            <TableCell className="text-right">
              <div className="flex items-center justify-end gap-1">
                {!user.isSystemAdmin && (
                  <RowAction
                    icon={ShieldPlus}
                    label={`Make ${user.username} system admin`}
                    title="Make system admin"
                    onClick={() =>
                      router.push(
                        `/access/policies/new?where=${INSTALLATION.type}/${INSTALLATION.id}&who=user/${user.id}`
                      )
                    }
                  />
                )}
                <RowAction
                  icon={Pencil}
                  label={`Edit ${user.username}`}
                  title="Edit"
                  onClick={() => setEditTarget(user)}
                />
                <RowAction
                  icon={Trash2}
                  label={`Delete ${user.username}`}
                  title="Delete"
                  onClick={() => handleDelete(user)}
                  busy={deleteUser.isPending && deleteUser.variables === user.id}
                  destructive
                />
              </div>
            </TableCell>
          </TableRow>
        ))}
      </ResourceTable>

      {editTarget && (
        <EditUserDialog
          user={editTarget}
          open={!!editTarget}
          onOpenChange={(open) => {
            if (!open) setEditTarget(null);
          }}
        />
      )}
    </>
  );
}
