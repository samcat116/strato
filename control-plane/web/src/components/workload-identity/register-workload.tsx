"use client";

import { useState } from "react";
import { Button } from "@/components/ui/button";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { workloadRegistrationsApi } from "@/lib/api/platform-services";
import { useInvalidatingMutation } from "@/lib/hooks/use-invalidating-mutation";
import type { Organization } from "@/types/api";

export function RegisterWorkload({
  organization,
  onCreated,
}: {
  organization: Organization;
  onCreated: (id: string) => void;
}) {
  const [open, setOpen] = useState(false);
  const [uri, setUri] = useState("");
  const [name, setName] = useState("");
  const create = useInvalidatingMutation(workloadRegistrationsApi.create, () => [
    ["workload-registrations"],
    ["workload-identities", organization.id],
  ]);
  return (
    <>
      <Button variant="outline" onClick={() => setOpen(true)}>
        Register identity
      </Button>
      {open && (
        <FormDialog
          open
          onOpenChange={setOpen}
          title="Register standalone workload"
          submitLabel="Register identity"
          description={`Register a SPIFFE ID in ${organization.name}. The workload is its own principal. Assign project roles separately.`}
          successMessage="Workload registered"
          errorFallback="Could not register workload"
          onSubmit={async () => {
            const registration = await create.mutateAsync({
              organizationId: organization.id,
              spiffeId: uri.trim(),
              displayName: name.trim() || undefined,
            });
            setUri("");
            setName("");
            onCreated(registration.id);
          }}
        >
          <Field id="workload-uri" label="SPIFFE ID">
            <Input
              id="workload-uri"
              required
              placeholder="spiffe://example.org/billing"
              value={uri}
              onChange={(e) => setUri(e.target.value)}
            />
          </Field>
          <Field id="workload-label" label="Display name (optional)">
            <Input
              id="workload-label"
              maxLength={128}
              value={name}
              onChange={(e) => setName(e.target.value)}
            />
          </Field>
        </FormDialog>
      )}
    </>
  );
}
