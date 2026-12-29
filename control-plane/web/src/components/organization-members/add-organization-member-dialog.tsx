"use client";

import { useState } from "react";

import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { warnAboutGrantCeilings } from "@/lib/grant-ceilings";
import { ApiError } from "@/lib/api/client";
import { errorMessage } from "@/lib/errors";
import { useAddOrganizationMember, useInvitableAccount } from "@/lib/hooks";
import type { OrganizationAccess } from "@/types/api";

const ACCESS: { value: OrganizationAccess; label: string }[] = [
  { value: "viewer", label: "Viewer" },
  { value: "operator", label: "Operator" },
  { value: "editor", label: "Editor" },
  { value: "admin", label: "Admin" },
];

/** Invite an existing user to the organization, with or without access to it. */
export function AddOrganizationMemberDialog({
  orgId,
  canGiveAccess,
  onClose,
}: {
  orgId: string;
  /** Whether the viewer may make the policy that a new member starts with. */
  canGiveAccess: boolean;
  onClose: () => void;
}) {
  const add = useAddOrganizationMember(orgId);
  const [email, setEmail] = useState("");
  const [access, setAccess] = useState<OrganizationAccess | "">("");
  const userEmail = email.trim();
  const { data: account, error: accountError } = useInvitableAccount(orgId, userEmail);

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="Invite Member"
      info="The user can accept in Profile within seven days. Access starts when they accept."
      submitLabel="Invite Member"
      pendingLabel="Inviting…"
      disabled={!account}
      onSubmit={async () => {
        if (!account) return;
        const result = await add.mutateAsync({
          userEmail,
          username: account.username,
          accountID: account.accountID,
          access: access || undefined,
        });
        if (access) {
          warnAboutGrantCeilings(result, `${account.username}'s ${access} access`);
        }
      }}
      successMessage={`Invited ${account?.username} (${userEmail})`}
      errorFallback="Failed to invite member"
    >
      <Field
        id="org-member-email"
        label="Email"
        hint="The user must already have a Strato account."
      >
        <Input
          id="org-member-email"
          type="email"
          placeholder="user@example.com"
          value={email}
          onChange={(event) => setEmail(event.target.value)}
          required
          autoFocus
        />
      </Field>
      <div role="status" className="text-sm break-words">
        {account && (
          <>
            <p>
              Invites <span className="font-medium">{account.username}</span>
              {account.displayName !== account.username && ` (${account.displayName})`}
            </p>
            <p className="text-muted-foreground">
              Check that this is who you mean. Strato doesn&apos;t verify email addresses.
            </p>
          </>
        )}
        {accountError && (
          <p className="text-destructive">
            {accountError instanceof ApiError && accountError.status === 404
              ? "No account uses this address."
              : errorMessage(accountError, "Could not look up this address")}
          </p>
        )}
      </div>
      {canGiveAccess && (
        <Field
          id="org-member-access"
          label="Access"
          info="For every folder and project in the organization, as a policy that you can change later. Without it, they can do what other policies let them do."
        >
          <NativeSelect
            id="org-member-access"
            value={access}
            onChange={(event) => setAccess(event.target.value as typeof access)}
          >
            <option value="">None</option>
            {ACCESS.map(({ value, label }) => (
              <option key={value} value={value}>
                {label}
              </option>
            ))}
          </NativeSelect>
        </Field>
      )}
    </FormDialog>
  );
}
