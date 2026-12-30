"use client";

import { useState } from "react";
import { Plus } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { workloadRegistrationsApi } from "@/lib/api/platform-services";
import { useInvalidatingMutation } from "@/lib/hooks/use-invalidating-mutation";
import type { Organization } from "@/types/api";

/** Registers a workload that is its own principal, in any organization. */
export function RegisterWorkload({ organizations }: { organizations: Organization[] }) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <Button disabled={organizations.length === 0} onClick={() => setOpen(true)}>
        <Plus />
        Register Workload
      </Button>
      {open && <RegisterWorkloadDialog organizations={organizations} onOpenChange={setOpen} />}
    </>
  );
}

function RegisterWorkloadDialog({
  organizations,
  onOpenChange,
}: {
  organizations: Organization[];
  onOpenChange: (open: boolean) => void;
}) {
  const [organizationId, setOrganizationId] = useState(
    organizations.length === 1 ? organizations[0].id : ""
  );
  const [uri, setUri] = useState("");
  const [name, setName] = useState("");
  const create = useInvalidatingMutation(workloadRegistrationsApi.create, (request) => [
    ["workload-registrations"],
    ["workload-identities", request.organizationId],
  ]);
  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Register Workload"
      submitLabel="Register Workload"
      description="The workload gets access from policies that name it. Registering it gives it none."
      successMessage="Workload registered"
      errorFallback="Could not register workload"
      onSubmit={async () => {
        await create.mutateAsync({
          organizationId,
          spiffeId: uri.trim(),
          displayName: name.trim() || undefined,
        });
      }}
    >
      <Field id="workload-organization" label="Organization">
        <NativeSelect
          id="workload-organization"
          required
          value={organizationId}
          onChange={(event) => setOrganizationId(event.target.value)}
        >
          <option value="" disabled>
            Choose an organization
          </option>
          {organizations.map(({ id, name }) => (
            <option key={id} value={id}>
              {name}
            </option>
          ))}
        </NativeSelect>
      </Field>
      <Field id="workload-uri" label="SPIFFE ID">
        <Input
          id="workload-uri"
          required
          placeholder="spiffe://example.org/billing"
          value={uri}
          onChange={(event) => setUri(event.target.value)}
        />
      </Field>
      <Field id="workload-label" label="Display name (optional)">
        <Input
          id="workload-label"
          maxLength={128}
          value={name}
          onChange={(event) => setName(event.target.value)}
        />
      </Field>
    </FormDialog>
  );
}
