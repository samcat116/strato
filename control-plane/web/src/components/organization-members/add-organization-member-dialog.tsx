"use client";

import { useState } from "react";

import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { warnAboutGrantCeilings } from "@/lib/grant-ceilings";
import { useAddOrganizationMember } from "@/lib/hooks";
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

  return (
    <FormDialog
      open
      onOpenChange={(open) => !open && onClose()}
      title="Invite Member"
      description="The user can accept in Profile within seven days. Access starts when they accept."
      submitLabel="Invite Member"
      pendingLabel="Inviting…"
      disabled={!userEmail}
      onSubmit={async () => {
        const result = await add.mutateAsync({
          userEmail,
          role: roleId || null,
        });
        if (role) {
          warnAboutGrantCeilings(result, `${userEmail}'s proposed ${role.name} role`);
        }
      }}
      successMessage={`Invited ${userEmail}`}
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
      <Field
        id="org-member-role"
        label="Role"
        hint={
          role
            ? "Applies to every folder and project in the organization."
            : "Without a role, the user only gets access you grant them on folders and projects."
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
