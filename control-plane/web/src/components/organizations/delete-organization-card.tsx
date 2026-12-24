"use client";

import { useState } from "react";
import { useRouter } from "next/navigation";
import { Trash2 } from "lucide-react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { organizationsApi } from "@/lib/api/organizations";
import { errorMessage } from "@/lib/errors";
import { useOrganization } from "@/providers";
import type { Organization } from "@/types/api";

/** The organization every installation starts with. The server keeps it, by name. */
const DEFAULT_ORGANIZATION = "Default Organization";

/** Render it only for someone who holds `org:delete` on the organization. */
export function DeleteOrganizationCard({
  organization,
}: {
  organization: Pick<Organization, "id" | "name">;
}) {
  const [open, setOpen] = useState(false);
  const isDefault = organization.name === DEFAULT_ORGANIZATION;

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-lg font-semibold">
          Delete Organization
        </CardTitle>
      </CardHeader>
      <CardContent className="flex flex-wrap items-center justify-between gap-4">
        <p className="max-w-2xl text-sm text-muted-foreground">
          {isDefault
            ? "This is the organization Strato was set up with, and it can't be deleted."
            : "Deletes its folders and projects, and every role held in it. First delete or move the VMs and sandboxes in its projects."}
        </p>
        <Button
          variant="destructive"
          disabled={isDefault}
          onClick={() => setOpen(true)}
        >
          <Trash2 className="h-4 w-4" />
          Delete Organization
        </Button>
      </CardContent>
      {open && (
        <DeleteOrganizationDialog
          organization={organization}
          onOpenChange={setOpen}
        />
      )}
    </Card>
  );
}

function DeleteOrganizationDialog({
  organization,
  onOpenChange,
}: {
  organization: Pick<Organization, "id" | "name">;
  onOpenChange: (open: boolean) => void;
}) {
  const router = useRouter();
  const { currentOrg, refresh, switchOrg } = useOrganization();
  const [typedName, setTypedName] = useState("");

  const handleDelete = async () => {
    await organizationsApi.delete(organization.id);
    // It is gone from here on, so a failure below must not read as a failed
    // delete. The server no longer has a current organization for this user,
    // and refuses new resources until it does.
    try {
      const next = (await refresh()).find(({ id }) => id !== organization.id);
      if (next && currentOrg?.id === organization.id) await switchOrg(next.id);
    } catch (error) {
      toast.error(errorMessage(error, "Failed to switch organizations"));
    }
    // The address may name the deleted organization.
    router.replace("/settings/organization");
  };

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title={`Delete ${organization.name}`}
      description="This deletes the organization's folders and projects, and every role held in it. It can't be undone."
      submitLabel="Delete Organization"
      pendingLabel="Deleting…"
      successMessage={`Organization "${organization.name}" deleted`}
      errorFallback="Failed to delete organization"
      destructive
      disabled={typedName.trim() !== organization.name.trim()}
      onSubmit={handleDelete}
    >
      <Field
        id="delete-organization-name"
        label={
          <span>
            Type <strong>{organization.name}</strong> to confirm
          </span>
        }
      >
        <Input
          id="delete-organization-name"
          value={typedName}
          onChange={(event) => setTypedName(event.target.value)}
          autoComplete="off"
          autoFocus
        />
      </Field>
    </FormDialog>
  );
}
