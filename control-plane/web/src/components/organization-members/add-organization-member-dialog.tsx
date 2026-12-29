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
import type { IAMBindableRole } from "@/types/api";

/** Invite an existing user to the organization, with or without a role on it. */
export function AddOrganizationMemberDialog({
  orgId,
  roles,
  onClose,
}: {
  orgId: string;
  /** Roles that can be granted on the organization. */
  roles: IAMBindableRole[];
  onClose: () => void;
}) {
  const add = useAddOrganizationMember(orgId);
  const [email, setEmail] = useState("");
  const [roleId, setRoleId] = useState("");
  const role = roles.find((candidate) => candidate.id === roleId);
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
          role: roleId || null,
        });
        if (role) {
          warnAboutGrantCeilings(result, `${account.username}'s proposed ${role.name} role`);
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
      <Field
        id="org-member-role"
        label="Role"
        info={
          role
            ? "Applies to every folder and project in the organization."
            : "Without a role, they only have the access you give them on folders and projects."
        }
      >
        <NativeSelect
          id="org-member-role"
          value={roleId}
          onChange={(event) => setRoleId(event.target.value)}
        >
          <option value="">No organization role</option>
          {roles.map((candidate) => (
            <option key={candidate.id} value={candidate.id}>
              {candidate.name}
            </option>
          ))}
        </NativeSelect>
      </Field>
    </FormDialog>
  );
}
