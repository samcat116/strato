"use client";

import { useState } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { Field } from "@/components/ui/field";
import { FormDialog } from "@/components/ui/form-dialog";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { ApiError } from "@/lib/api/client";
import { serviceAccountsApi, type ServiceAccount } from "@/lib/api/platform-services";
import type { ServiceAccountRole } from "@/lib/hooks/use-project-integrations";
import { useInvalidatingMutation } from "@/lib/hooks/use-invalidating-mutation";
import type { Project } from "@/lib/api/projects";
import { roleLabel, seededRoles } from "./identity";

/**
 * Lets something outside Strato act in it: a service account with a SPIFFE ID
 * and a role, which are three requests. When one fails, the dialog stays open and
 * the next try goes on from there instead of making a second account.
 */
export function ConnectWorkloadDialog({
  projects,
  onConnected,
  onOpenChange,
}: {
  projects: Project[];
  onConnected: (id: string) => void;
  onOpenChange: (open: boolean) => void;
}) {
  const [name, setName] = useState("");
  const [projectId, setProjectId] = useState(projects[0]?.id ?? "");
  // The viewer can lose the right to give out roles there while this is open.
  const isOffered = projects.some((project) => project.id === projectId);
  const [role, setRole] = useState<ServiceAccountRole>("viewer");
  const [spiffeId, setSpiffeId] = useState("");
  const [account, setAccount] = useState<ServiceAccount>();
  const [isNamed, setIsNamed] = useState(false);
  /** Set once the SPIFFE ID may be on the account, so that no second one is added. */
  const [mayBeNamed, setMayBeNamed] = useState(false);
  /** The account an earlier try asked for without hearing whether it was made. */
  const [unanswered, setUnanswered] = useState<{ projectId: string; name: string }>();

  const queryClient = useQueryClient();

  const createAccount = async () => {
    const wanted = { projectId, name: name.trim() };
    try {
      return await serviceAccountsApi.create(wanted.projectId, { name: wanted.name });
    } catch (error) {
      if (isUnanswered(error)) {
        setUnanswered(wanted);
      } else if (
        error instanceof ApiError &&
        error.status === 409 &&
        unanswered?.projectId === wanted.projectId &&
        unanswered.name === wanted.name
      ) {
        // It may also be somebody else's, with access of its own, so a person
        // has to look before a SPIFFE ID is added to it.
        void queryClient.invalidateQueries({ queryKey: ["workload-identities"] });
        throw new Error(
          `${wanted.name} exists, maybe from your last try. If it is yours, open it in the list and add the SPIFFE ID and role there.`
        );
      }
      throw error;
    }
  };

  const nameAccount = async (id: string) => {
    const wanted = spiffeId.trim();
    try {
      await serviceAccountsApi.createRegistration(id, wanted);
    } catch (error) {
      if (isUnanswered(error)) setMayBeNamed(true);
      const status = error instanceof ApiError ? error.status : undefined;
      if (account && status === 409) {
        // An earlier try may have got this far without hearing back.
        const names = await serviceAccountsApi.listRegistrations(id);
        if (names.some(({ spiffeId }) => spiffeId === storedSpiffeId(wanted))) return;
      }
      // Invalid or somebody else's, so no earlier try added it either.
      if (status === 400 || status === 409) setMayBeNamed(false);
      throw error;
    }
  };

  const connect = useInvalidatingMutation(
    async () => {
      const created = account ?? (await createAccount());
      setAccount(created);
      // The role comes last, so that nothing has access before all of it worked.
      if (!isNamed) {
        await nameAccount(created.id);
        setIsNamed(true);
      }
      await serviceAccountsApi.setProjectRole(created.id, role);
      return created;
    },
    () => [["workload-identities"], ["service-accounts"], ["access-policies"]]
  );

  return (
    <FormDialog
      open
      onOpenChange={onOpenChange}
      title="Connect a Workload"
      info="For software that runs outside Strato, such as a CI job. It signs in with its SPIFFE ID and may do what its role allows. VMs and sandboxes already have an identity."
      submitLabel={account ? "Try Again" : "Connect Workload"}
      pendingLabel="Connecting…"
      disabled={!isOffered}
      successMessage={`${name.trim()} connected`}
      errorFallback="Failed to connect the workload"
      onSubmit={async () => onConnected((await connect.mutateAsync(undefined)).id)}
    >
      <Field id="workload-name" label="Name">
        <Input
          id="workload-name"
          value={name}
          onChange={(event) => setName(event.target.value)}
          placeholder="ci-deployer"
          disabled={!!account}
          required
          autoFocus
        />
      </Field>
      <Field id="workload-spiffe-id" label="SPIFFE ID">
        <Input
          id="workload-spiffe-id"
          value={spiffeId}
          onChange={(event) => setSpiffeId(event.target.value)}
          placeholder="spiffe://example.org/ci/deploy"
          className="font-mono"
          disabled={isNamed || mayBeNamed}
          required
        />
      </Field>
      <div className="grid gap-4 sm:grid-cols-2">
        <Field id="workload-project" label="Project">
          <NativeSelect
            id="workload-project"
            value={isOffered ? projectId : ""}
            onChange={(event) => setProjectId(event.target.value)}
            disabled={!!account}
            required
          >
            {!isOffered && (
              <option value="" disabled>
                Choose a project
              </option>
            )}
            {projects.map((project) => (
              <option key={project.id} value={project.id}>
                {project.name}
              </option>
            ))}
          </NativeSelect>
        </Field>
        <Field id="workload-role" label="Role">
          <NativeSelect
            id="workload-role"
            value={role}
            onChange={(event) => setRole(event.target.value as ServiceAccountRole)}
          >
            {seededRoles.map((value) => (
              <option key={value} value={value}>
                {roleLabel(value)}
              </option>
            ))}
          </NativeSelect>
        </Field>
      </div>
      {account && (
        <p className="text-sm text-warning">
          The service account {account.name} exists, but{" "}
          {isNamed || mayBeNamed ? "it has no role yet." : "nothing can use it yet."}
        </p>
      )}
    </FormDialog>
  );
}

/** Whether a request may have worked although it failed: no answer, or a gateway's. */
function isUnanswered(error: unknown): boolean {
  return !(error instanceof ApiError) || error.status >= 500;
}

/** The registry keeps an ID that is only a trust domain with a slash at the end. */
function storedSpiffeId(id: string): string {
  return /^spiffe:\/\/[^/]+$/.test(id) ? `${id}/` : id;
}
