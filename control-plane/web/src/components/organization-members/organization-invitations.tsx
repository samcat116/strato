"use client";

import { roleLabel } from "@/components/workload-identity/identity";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { toast } from "sonner";

import { Button } from "@/components/ui/button";
import { QueryErrorNotice } from "@/components/ui/query-error-notice";
import { organizationsApi } from "@/lib/api/organizations";
import { errorMessage } from "@/lib/errors";
import { formatDate } from "@/lib/format-time";
import { useAuth, useOrganization } from "@/providers";
import type { OrganizationInvitation } from "@/types/api";

/** With an organization, show the admin's outbox. Otherwise show the user's inbox. */
export function OrganizationInvitations({ orgId }: { orgId?: string }) {
  const { user } = useAuth();
  const client = useQueryClient();
  const { refresh } = useOrganization();
  const queryKey = ["organization-invitations", orgId, user?.id];
  const query = useQuery({
    queryKey,
    enabled: !!user,
    queryFn: ({ signal }) => organizationsApi.listInvitations(orgId, signal),
  });
  const respond = useMutation({
    mutationFn: ({ invite, accept }: { invite: OrganizationInvitation; accept: boolean }) =>
      accept ? organizationsApi.acceptInvitation(invite) : organizationsApi.cancelInvitation(invite),
    onSuccess: async (_, { invite, accept }) => {
      if (accept) {
        toast.success(`Joined ${invite.organizationName}`);
        await refresh();
        await client.invalidateQueries({ queryKey: ["permissions"] });
      } else {
        toast.success(orgId ? "Invitation withdrawn" : "Invitation declined");
      }
    },
    onError: (error) => toast.error(errorMessage(error, "Could not update invitation")),
    onSettled: () => client.invalidateQueries({ queryKey }),
  });

  if (!query.error && !query.data?.length) return null;

  return (
    <section className="mb-4 space-y-3 rounded-lg border p-4">
      <h2 className="font-medium">{orgId ? "Pending invitations" : "Organization invitations"}</h2>
      <QueryErrorNotice
        resource="invitations"
        error={query.error}
        hasData={!!query.data}
        onRetry={() => void query.refetch()}
      />
      {query.data?.map((invite) => (
        <div key={invite.id} className="flex flex-wrap items-center gap-2 text-sm">
          <div className="min-w-0 flex-1 break-words">
            <p>{orgId ? `${invite.username} (${invite.userEmail})` : invite.organizationName}</p>
            <p className="text-muted-foreground">
              {invite.role ? roleLabel(invite.role) : "No access yet"} · Expires {formatDate(invite.expiresAt)}
            </p>
          </div>
          {!orgId && (
            <Button
              type="button"
              size="sm"
              disabled={respond.isPending}
              onClick={() => respond.mutate({ invite, accept: true })}
            >
              Accept
            </Button>
          )}
          <Button
            type="button"
            size="sm"
            variant="outline"
            disabled={respond.isPending}
            onClick={() => respond.mutate({ invite, accept: false })}
          >
            {orgId ? "Withdraw" : "Decline"}
          </Button>
        </div>
      ))}
    </section>
  );
}
